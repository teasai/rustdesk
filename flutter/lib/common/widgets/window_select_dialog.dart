import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/window_model.dart';

/// Lists the controlled side's configured windows and lets the user switch
/// between whole-system capture and one specific window.
void showWindowSelectDialog(FFI ffi) {
  final model = ffi.windowModel;
  model.requestWindowList();

  ffi.dialogManager.show((setState, close, context) {
    return CustomAlertDialog(
      title: Text(translate('Select window')),
      content: AnimatedBuilder(
        animation: model,
        builder: (context, _) {
          if (model.loading) {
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
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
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
                  close();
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
                      close();
                    },
                  ),
            ],
          );
        },
      ),
      actions: [
        TextButton(
          onPressed: () => model.requestWindowList(),
          child: Text(translate('Refresh')),
        ),
        TextButton(
          onPressed: close,
          child: Text(translate('Close')),
        ),
      ],
    );
  });
}
