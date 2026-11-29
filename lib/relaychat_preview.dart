import 'package:flutter/material.dart';

import 'relaychat/presentation/relaychat_home.dart';
import 'relaychat/preview/preview_gateway.dart';

void main() => runApp(MaterialApp(
      title: 'RelayChat - offline preview',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff176b59)),
        useMaterial3: true,
      ),
      home: RelayChatHome(gateway: PreviewGateway(), preview: true),
    ));
