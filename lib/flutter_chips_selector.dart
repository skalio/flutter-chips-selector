library flutter_chips_selector;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

typedef ChipsBuilder<T> = Widget Function(
  BuildContext context,
  ChipsSelectorState<T> state,
  T data,
);
typedef ChipsInputSuggestions<T> = FutureOr<List<T>> Function(String query);
typedef ParsedItems<T> = FutureOr<List<T>> Function(String query);

class ChipsSelector<T> extends StatefulWidget {
  const ChipsSelector({
    Key? key,
    this.initialValue = const [],
    required this.chipBuilder,
    required this.suggestionBuilder,
    required this.findSuggestions,
    required this.onChanged,
    this.parseOnLeaving,
    this.decoration,
    this.style,
    this.autofocus,
    this.keyboardBrightness = Brightness.light,
    this.textInputType = TextInputType.text,
    this.textInputAction = TextInputAction.done,
    this.labelColor,
    this.currentFocus,
    this.nextFocus,
    this.suggestionPadding = const EdgeInsets.symmetric(vertical: 8),
    this.textEditingController,
  }) : super(key: key);

  /// Builds the chip for a selected item.
  ///
  /// The text row keeps the height of a default themed [Chip], so the field only keeps one height
  /// when these chips are as tall as that.
  final ChipsBuilder<T> chipBuilder;
  final ChipsBuilder<T> suggestionBuilder;
  final ChipsInputSuggestions findSuggestions;

  // TODO we should replace this with set since we enforce uniqueness in selectSuggestion anyways
  final List<T> initialValue;

  // TODO we should rename this to onChangeChips or something like that
  final ValueChanged<List<T>> onChanged;

  final ParsedItems<T>? parseOnLeaving;
  final InputDecoration? decoration;
  final TextStyle? style;
  final Color? labelColor;
  final TextInputType? textInputType;
  final TextInputAction? textInputAction;

  final bool? autofocus;
  final Brightness keyboardBrightness;

  final FocusNode? currentFocus;
  final FocusNode? nextFocus;

  /// Padding to add to the box containing the list of suggestions
  final EdgeInsets suggestionPadding;

  final TextEditingController? textEditingController;

  @override
  State<StatefulWidget> createState() => ChipsSelectorState<T>();
}

class ChipsSelectorState<T> extends State<ChipsSelector<T>> {
  /// Focus nodes either owned by [this] or borrowed from [widget.currentFocus] / [widget.nextFocus]
  late FocusNode _textFieldFocusNode;
  late FocusNode _nextFocusNode;

  void _setupFocusNodes() {
    _textFieldFocusNode = widget.currentFocus ?? FocusNode();
    _textFieldFocusNode.addListener(_textFieldFocusListener);
    _nextFocusNode = widget.nextFocus ?? FocusNode();
  }

  void _disposeFocusNodes() {
    _textFieldFocusNode.removeListener(_textFieldFocusListener);
    if (widget.currentFocus == null) {
      _textFieldFocusNode.dispose();
    }
    if (widget.nextFocus == null) {
      _nextFocusNode.dispose();
    }
  }

  void _updateFocusNodes(ChipsSelector oldWidget) {
    if (oldWidget.currentFocus != widget.currentFocus) {
      _textFieldFocusNode.removeListener(_textFieldFocusListener);
      if (oldWidget.currentFocus == null) {
        _textFieldFocusNode.dispose();
      }
      _textFieldFocusNode = widget.currentFocus ?? FocusNode();
      _textFieldFocusNode.addListener(_textFieldFocusListener);
    }
    if (oldWidget.nextFocus != widget.nextFocus) {
      if (oldWidget.nextFocus == null) {
        _nextFocusNode.dispose();
      }
      _nextFocusNode = widget.nextFocus ?? FocusNode();
    }
  }

  late TextEditingController _textController;
  final ScrollController _overlayScrollController = ScrollController();
  final GlobalKey editKey = GlobalKey();
  @visibleForTesting
  OverlayEntry? suggestionOverlayEntry;
  final LayerLink _layerLink = LayerLink();
  Timer? searchOnStoppedTyping;

  final GlobalKey _endOfChips = GlobalKey(), _chipsArea = GlobalKey();
  static const double _wrapSpacing = 2;
  final ValueNotifier<double?> _textInputWidth = ValueNotifier(null);

  final FocusNode _focusableActionDetectorFocusNode = FocusNode(
    debugLabel: "#chip selector: focusableActionDetector focus node",
    skipTraversal: true,
  );

  final FocusNode _rawKeyboardListenerFocusNode = FocusNode(
    debugLabel: "#chip selector: rawKeyboardListener focus node",
    skipTraversal: true,
  );

  /// The chips that are already included
  List<T> _activeChips = [];

  /// Suggestions returned by [widget.findSuggestions]
  /// filtered to remove duplicates that are already in [_activeChips]
  List<T> _suggestionsWithoutActiveChips = [];

  int _selectedIndex = -1;
  int get selectedSuggestionIndex => _selectedIndex;
  Duration _scrollDuration = const Duration(milliseconds: 100);
  double _suggestionItemHeight = 65;

  @override
  void initState() {
    super.initState();
    _textController = widget.textEditingController ?? TextEditingController();
    _activeChips.addAll(widget.initialValue);
    _setupFocusNodes();
  }

  void _textFieldFocusListener() {
    setState(() {});
    if (_textFieldFocusNode.hasFocus) {
      if (suggestionOverlayEntry != null) return;
      suggestionOverlayEntry = _createOverlayEntry();
      Overlay.of(context).insert(suggestionOverlayEntry!);
    } else {
      suggestionOverlayEntry?.remove();
      suggestionOverlayEntry?.dispose();
      suggestionOverlayEntry = null;
      if (widget.parseOnLeaving != null) {
        final parsed = widget.parseOnLeaving!(_textController.text);
        if (parsed is Future<List<T>>) {
          final parsedText = _textController.text;
          parsed.then((entries) {
            // a late result must not replace what was typed in the meantime
            if (!mounted || _textController.text != parsedText) return;
            entries.forEach(selectSuggestion);
          });
        } else {
          parsed.forEach(selectSuggestion);
        }
      }
    }
  }

  @override
  void didUpdateWidget(covariant ChipsSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.textEditingController != widget.textEditingController) {
      if (oldWidget.textEditingController == null) {
        _textController.dispose();
      }
      _textController = widget.textEditingController ?? TextEditingController();
    }

    if (!listEquals(oldWidget.initialValue, widget.initialValue)) {
      _activeChips = [...widget.initialValue];
      _textController.clear();
    }
    _updateFocusNodes(oldWidget);
  }

  @override
  void dispose() {
    if (widget.textEditingController == null) {
      _textController.dispose();
    }
    searchOnStoppedTyping?.cancel();
    _textInputWidth.dispose();
    _overlayScrollController.dispose();
    _focusableActionDetectorFocusNode.dispose();
    _rawKeyboardListenerFocusNode.dispose();
    _disposeFocusNodes();
    suggestionOverlayEntry?.remove();
    suggestionOverlayEntry?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _buildChipsControl();
  }

  Widget _buildChipsControl() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Expanded(
          // same group as the suggestions, so taps on the field do not close them
          child: TapRegion(
            groupId: this,
            // the whole field, so the suggestions line up with its edges
            child: CompositedTransformTarget(
              link: this._layerLink,
              child: GestureDetector(
                onTap: _textFieldFocusNode.hasFocus ? null : _textFieldFocusNode.requestFocus,
                child: MouseRegion(
                  cursor: SystemMouseCursors.text,
                  child: _HoverBuilder(
                    builder: (isHovering) => InputDecorator(
                      isFocused: _textFieldFocusNode.hasFocus,
                      isEmpty: _textController.text.isEmpty && _activeChips.isEmpty,
                      isHovering: isHovering,
                      decoration: widget.decoration?.copyWith(
                            labelStyle: TextStyle(color: widget.labelColor),
                          ) ??
                          const InputDecoration(),
                      child: FocusTraversalGroup(
                        // spans the content width, so the text width is measured against its real end
                        child: SizedBox(
                          key: _chipsArea,
                          width: double.infinity,
                          child: Wrap(
                            spacing: _wrapSpacing,
                            runSpacing: 2,
                            alignment: WrapAlignment.start,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            direction: Axis.horizontal,
                            children: _getWrapWidgets(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  List<Widget> _getWrapWidgets() {
    List<Widget> wrapWidgets = [];
    _activeChips.forEach((item) {
      wrapWidgets.add(widget.chipBuilder(context, this, item));
    });
    // only with chips, as its wrap spacing would indent the text
    if (_activeChips.isNotEmpty) wrapWidgets.add(SizedBox(key: _endOfChips, width: 0));
    _updateTextInputWidth();
    wrapWidgets.add(_buildInput());
    return wrapWidgets;
  }

  Widget _buildInput() {
    return ValueListenableBuilder<double?>(
      valueListenable: _textInputWidth,
      builder: (context, textInputWidth, _) => Container(
        width: textInputWidth,
        child: FocusableActionDetector(
          focusNode: _focusableActionDetectorFocusNode,
          shortcuts: {
            LogicalKeySet(LogicalKeyboardKey.arrowDown): const _SuggestionsTraverseDownIntent(),
            LogicalKeySet(LogicalKeyboardKey.arrowUp): const _SuggestionsTraverseUpIntent(),
            LogicalKeySet(LogicalKeyboardKey.enter): const SelectIntent(),
            LogicalKeySet(LogicalKeyboardKey.delete): const _DeleteLastChipIntent(),
            LogicalKeySet(LogicalKeyboardKey.backspace): const _DeleteLastChipIntent(),
          },
          actions: {
            if (_textController.text.length == 0 && _activeChips.length > 0)
              _DeleteLastChipIntent: CallbackAction<_DeleteLastChipIntent>(
                onInvoke: (_) {
                  setState(() {
                    _activeChips.removeLast();
                  });
                  widget.onChanged(_activeChips);

                  return;
                },
              ),
            SelectIntent: CallbackAction<SelectIntent>(
              onInvoke: (_) => _onEnterSelectOrMoveNextFocus(),
            ),
            _SuggestionsTraverseDownIntent: CallbackAction<DirectionalFocusIntent>(
              onInvoke: (intent) {
                assert(intent.direction == TraversalDirection.down);
                if (_suggestionsWithoutActiveChips.length > 0) {
                  setState(
                    () {
                      _selectedIndex =
                          (_selectedIndex + 1 >= _suggestionsWithoutActiveChips.length) ? 0 : _selectedIndex + 1;
                      suggestionOverlayEntry?.markNeedsBuild();
                    },
                  );
                  _scrollDown();
                }
                return;
              },
            ),
            _SuggestionsTraverseUpIntent: CallbackAction<DirectionalFocusIntent>(
              onInvoke: (intent) {
                assert(intent.direction == TraversalDirection.up);
                if (_suggestionsWithoutActiveChips.length > 0) {
                  setState(
                    () {
                      _selectedIndex =
                          (_selectedIndex - 1 < 0) ? _suggestionsWithoutActiveChips.length - 1 : _selectedIndex - 1;
                      suggestionOverlayEntry?.markNeedsBuild();
                    },
                  );
                  _scrollUp();
                }
                return;
              },
            ),
          },
          child: Stack(
            alignment: AlignmentDirectional.centerStart,
            children: [
              // keeps the row a chip's height, so the first chip does not grow the field
              const ExcludeFocus(
                child: Visibility(
                  visible: false,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: Chip(label: Text(""), materialTapTargetSize: MaterialTapTargetSize.shrinkWrap),
                ),
              ),
              // the text is only one line tall, so taps above and below it place the cursor here
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (details) => _placeCursorAt(details.globalPosition),
                ),
              ),
              TextField(
                focusNode: _textFieldFocusNode,
                controller: _textController,
                keyboardType: widget.textInputType,
                textInputAction: widget.textInputAction,
                keyboardAppearance: widget.keyboardBrightness,
                key: editKey,
                enableSuggestions: false,
                autocorrect: false,
                onTapOutside: (_) {
                  // do nothing, especially not the default behaviour
                  // we handle the unfocus in our overlay with a TapRegion
                },
                onSubmitted: (_) {},
                onEditingComplete: () {},
                onChanged: (String newText) async {
                  //wait some time after user has stopped typing
                  const duration = Duration(milliseconds: 100);
                  if (searchOnStoppedTyping != null) {
                    setState(() => searchOnStoppedTyping!.cancel()); // clear timer
                  }
                  setState(
                    () => searchOnStoppedTyping = new Timer(duration, () async {
                      if (newText.length > 1) {
                        List<T> _suggestionsResult = (await widget.findSuggestions(newText)).cast();
                        // results for text that has changed since (typed on, or picked as a chip) are stale
                        if (!mounted || _textController.text != newText) return;
                        setState(() {
                          _suggestionsWithoutActiveChips =
                              _suggestionsResult.where((element) => !_activeChips.contains(element)).toList();
                          if (_suggestionsWithoutActiveChips.length > 0) {
                            _selectedIndex = 0;
                          } else {
                            _selectedIndex = -1;
                          }
                        });
                      } else {
                        _suggestionsWithoutActiveChips.clear();
                        _selectedIndex = -1;
                      }
                      suggestionOverlayEntry?.markNeedsBuild();
                    }),
                  );
                },
                minLines: 1,
                maxLines: 1,
                autofocus: widget.autofocus ?? true,
                style: widget.style ?? Theme.of(context).textTheme.bodyMedium,
                cursorColor: Theme.of(context).textSelectionTheme.cursorColor,
                // the outer InputDecorator decorates chips and text together, so no own padding, border or fill
                decoration: const InputDecoration(
                  isCollapsed: true,
                  contentPadding: EdgeInsets.zero,
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  disabledBorder: InputBorder.none,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _onEnterSelectOrMoveNextFocus() {
    if (_selectedIndex > -1) {
      selectSuggestion(_suggestionsWithoutActiveChips[_selectedIndex]);
      setState(() {
        _selectedIndex = -1;
      });
    } else {
      _nextFocusNode.requestFocus();
    }
  }

  bool get _overlayIsVisible => _suggestionsWithoutActiveChips.isNotEmpty;
  OverlayEntry _createOverlayEntry() {
    return OverlayEntry(
      builder: (context) {
        return Positioned(
          width: _layerLink.leaderSize?.width,
          child: CompositedTransformFollower(
            link: this._layerLink,
            showWhenUnlinked: false,
            targetAnchor: Alignment.bottomLeft,
            child: FocusScope(
              debugLabel: "Suggestion Overlay Focus Scope",
              child: Material(
                elevation: 4.0,
                child: TapRegion(
                  groupId: this,
                  behavior: HitTestBehavior.opaque,
                  onTapOutside: !_overlayIsVisible //
                      ? null
                      : (_) => FocusScope.of(context).unfocus(),
                  // Visibility is down here because we still want to use the tapRegion of the overlay
                  // if we introduce another tap region outside the overlay for unfocusing the textField
                  // we get the same issues as if we used the default onTapOutside of TextField
                  child: Visibility(
                    visible: _overlayIsVisible,
                    child: LimitedBox(
                      //suggestion list shall be one third of the viewport max
                      maxHeight: MediaQuery.of(context).size.height / 3,
                      child: ListView.builder(
                        controller: _overlayScrollController,
                        shrinkWrap: true,
                        addAutomaticKeepAlives: true,
                        padding: widget.suggestionPadding,
                        itemCount: _suggestionsWithoutActiveChips.length,
                        itemBuilder: (BuildContext context, int index) {
                          // a Material, not a colored box, so suggestion ink and tile colors stay visible
                          return Material(
                            color: _selectedIndex == index ? Theme.of(context).hoverColor : Colors.transparent,
                            child: widget.suggestionBuilder(context, this, _suggestionsWithoutActiveChips[index]),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  void deleteChip(T data) {
    setState(() {
      _activeChips.remove(data);
      widget.onChanged(_activeChips);
    });
  }

  void selectSuggestion(T data) {
    bool exists = _activeChips.any((m) => m == data);
    if (!exists) {
      setState(() {
        _textController.clear();
        _activeChips.add(data);
        _suggestionsWithoutActiveChips.clear();
      });
      widget.onChanged(_activeChips);
      suggestionOverlayEntry?.markNeedsBuild();
    }
  }

  void triggerChange() {
    widget.onChanged(_activeChips);
  }

  void clearInput() {
    setState(() {
      _textController.clear();
      _activeChips = [];
      _selectedIndex = -1;
      _suggestionsWithoutActiveChips = [];
    });
  }

  void _scrollUp() {
    if (_selectedIndex <= 3) {
      if (_overlayScrollController.offset - _suggestionItemHeight > _overlayScrollController.position.minScrollExtent) {
        _overlayScrollController.animateTo(_overlayScrollController.offset - _suggestionItemHeight,
            duration: _scrollDuration, curve: Curves.easeIn);
      } else {
        _overlayScrollController.animateTo(_overlayScrollController.position.minScrollExtent,
            duration: _scrollDuration, curve: Curves.easeIn);
      }
    } else {
      _overlayScrollController.animateTo(_overlayScrollController.position.maxScrollExtent,
          duration: _scrollDuration, curve: Curves.easeIn);
    }
  }

  void _scrollDown() {
    if (_selectedIndex >= 3) {
      if (_overlayScrollController.offset + _suggestionItemHeight < _overlayScrollController.position.maxScrollExtent) {
        _overlayScrollController.animateTo(_overlayScrollController.offset + _suggestionItemHeight,
            duration: _scrollDuration, curve: Curves.easeIn);
      } else {
        _overlayScrollController.animateTo(_overlayScrollController.position.maxScrollExtent,
            duration: _scrollDuration, curve: Curves.easeIn);
      }
    } else {
      _overlayScrollController.animateTo(0, duration: _scrollDuration, curve: Curves.easeIn);
    }
  }

  void _placeCursorAt(Offset globalPosition) {
    _textFieldFocusNode.requestFocus();
    final Object? textField = editKey.currentState;
    if (textField is TextSelectionGestureDetectorBuilderDelegate) {
      textField.editableTextKey.currentState?.renderEditable.selectPositionAt(
        from: globalPosition,
        cause: SelectionChangedCause.tap,
      );
    }
  }

  void _updateTextInputWidth() {
    // also on the first frame, so initial chips do not push the text onto a line of its own
    SchedulerBinding.instance.addPostFrameCallback(
      (_) {
        final endOfChips = _endOfChips.currentContext?.findRenderObject() as RenderBox?;
        final textStart = endOfChips ?? editKey.currentContext?.findRenderObject() as RenderBox?;
        final chipsArea = _chipsArea.currentContext?.findRenderObject() as RenderBox?;
        if (!mounted || textStart == null || chipsArea == null) return;
        const minimumAllowedInputTextWidth = 100.0;
        // relative to the chips area, so transforms above the field do not skew it
        final double start =
            textStart.localToGlobal(Offset.zero, ancestor: chipsArea).dx + (endOfChips != null ? _wrapSpacing : 0);
        // floored, so rounding never pushes the text onto the next line
        final double remainingGapWidth = (chipsArea.size.width - start).floorToDouble();
        _textInputWidth.value = remainingGapWidth > minimumAllowedInputTextWidth ? remainingGapWidth : double.infinity;
      },
    );
  }
}

class _SuggestionsTraverseDownIntent extends DirectionalFocusIntent {
  const _SuggestionsTraverseDownIntent() : super(TraversalDirection.down);
}

class _SuggestionsTraverseUpIntent extends DirectionalFocusIntent {
  const _SuggestionsTraverseUpIntent() : super(TraversalDirection.up);
}

class _DeleteLastChipIntent extends Intent {
  const _DeleteLastChipIntent();
}

class _HoverBuilder extends StatefulWidget {
  const _HoverBuilder({required this.builder});

  final Widget Function(bool isHovering) builder;

  @override
  State<_HoverBuilder> createState() => _HoverBuilderState();
}

class _HoverBuilderState extends State<_HoverBuilder> {
  bool hovering = false;
  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(
        () => hovering = true,
      ),
      onExit: (_) => setState(
        () => hovering = false,
      ),
      child: widget.builder(hovering),
    );
  }
}
