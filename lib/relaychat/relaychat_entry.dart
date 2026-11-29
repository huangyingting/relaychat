import 'package:flutter/material.dart';
import 'package:ox_common/utils/ox_userinfo_manager.dart';
import 'package:ox_common/utils/storage_key_tool.dart';
import 'package:ox_common/utils/user_config_tool.dart';
import 'package:ox_home/page/launch_page_view.dart';

import 'infrastructure/oxchat_gateway.dart';
import 'presentation/relaychat_home.dart';

class RelayChatEntry extends StatelessWidget {
  const RelayChatEntry({super.key});

  @override
  Widget build(BuildContext context) => FutureBuilder<void>(
        future: OXUserInfoManager.sharedInstance.localDataReady,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Scaffold(
                body: Center(child: CircularProgressIndicator()));
          }
          final passcode = UserConfigTool.getSetting(
              StorageSettingKey.KEY_PASSCODE.name,
              defaultValue: '');
          // Keep upstream's unlock flow until our shell has its own lock screen.
          if (passcode.isNotEmpty) return const LaunchPageView();
          return RelayChatHome(
            gateway: OxchatGateway(),
            onOpenBootstrap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const LaunchPageView()),
            ),
          );
        },
      );
}
