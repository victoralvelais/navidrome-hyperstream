import 'package:flutter/material.dart';

import 'app_icon.dart';

class SearchFieldIcon extends StatelessWidget {
  const SearchFieldIcon(this.focusNode, {super.key, this.size});

  final FocusNode focusNode;
  final double? size;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: focusNode,
    builder: (context, _) => focusNode.hasFocus
        ? IconButton(
            tooltip: 'Hide keyboard',
            onPressed: () => focusNode.unfocus(),
            icon: const Icon(Icons.keyboard_hide_outlined),
          )
        : AppIcon(Icons.search_rounded, size: size),
  );
}
