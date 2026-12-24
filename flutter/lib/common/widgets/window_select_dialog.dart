import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/window_model.dart';

/// Lists the controlled side's visible windows and lets the user switch
/// between whole-system capture and one specific window.
///
/// When [initialChoice] is true, closing the dialog without choosing falls back
/// to whole-system capture and clears the initial-selection pending state.
void showWindowSelectDialog(FFI ffi, {bool initialChoice = false}) {
  final model = ffi.windowModel;
  model.requestWindowList();

  ffi.dialogManager.show((setState, close, context) {
    void closeAndFinish() {
      if (initialChoice) {
        model.endInitialSelection();
      }
      close();
    }

    return CustomAlertDialog(
      title: Text(translate(initialChoice
          ? 'Select a window to control, or whole system'
          : 'Select window')),
      content: AnimatedBuilder(
        animation: model,
        builder: (context, _) {
          if (model.loading && model.windows.isEmpty) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: const [
                SizedBox(height: 20),
                Center(child: CircularProgressIndicator()),
                SizedBox(height: 20),
              ],
            );
          }
          if (model.error.isNotEmpty) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(translate(model.error)),
                SizedBox(height: 8),
              ],
            );
          }
          final selected = model.selectedHwnd;
          return SizedBox(
            width: 480,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 480),
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(
                    leading: Icon(Icons.desktop_windows),
                    title: Text(translate('Whole system')),
                    subtitle: Text(translate('Control entire desktop')),
                    trailing: selected.isEmpty
                        ? Icon(Icons.check,
                            color: Theme.of(context).colorScheme.primary)
                        : null,
                    onTap: () {
                      model.selectWholeSystem();
                      closeAndFinish();
                    },
                  ),
                  const Divider(height: 1),
                  if (model.windows.isEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                      child: Text(translate('No windows available')),
                    )
                  else
                    for (final window in model.windows)
                      ListTile(
                        leading: Icon(Icons.picture_in_picture_alt),
                        title: Text(window.title.isEmpty
                            ? translate('Untitled window')
                            : window.title),
                        subtitle: Text(
                            '${window.exe}  ${window.width}x${window.height}'),
                        trailing: window.hwnd == selected
                            ? Icon(Icons.check,
                                color: Theme.of(context).colorScheme.primary)
                            : null,
                        onTap: () {
                          model.selectWindow(window);
                          closeAndFinish();
                        },
                      ),
                ],
              ),
            ),
          );
        },
      ),
      actions: [
        TextButton(
          onPressed: () => model.requestWindowList(),
          child: Text(translate('Refresh')),
        ),
        TextButton(
          onPressed: closeAndFinish,
          child: Text(translate(initialChoice ? 'Use whole system' : 'Close')),
        ),
      ],
    );
  });
}
