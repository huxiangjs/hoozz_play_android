///
/// Created on 2023/09/03
///
/// Author: Hoozz (huxiangjs@foxmail.com)
///

import 'package:flutter/material.dart';
import 'package:hoozz_play/core/vpn_ctrl.dart';
import 'package:hoozz_play/l10n/app_localizations.dart';

class HoozzPlayHomePage extends StatefulWidget {
  const HoozzPlayHomePage({super.key});

  @override
  State<HoozzPlayHomePage> createState() => _HoozzPlayHomePageState();
}

class _ItemInfo {
  String icon;
  String name;
  String page;
  _ItemInfo(this.icon, this.name, this.page);
}

class _HoozzPlayHomePageState extends State<HoozzPlayHomePage> {
  final List<_ItemInfo> _itemList = [
    _ItemInfo('images/product_view_mlx90640.png', 'MLX90640', '/mlx90640'),
    _ItemInfo(
      'images/product_view_remote_switch.png',
      'REMOTE SW',
      '/remote_sw',
    ),
    _ItemInfo('images/product_view_voice_led.png', 'VOICE LED', '/voice_led'),
    _ItemInfo(
      'images/product_view_button_led.png',
      'BUTTON LED',
      '/button_led',
    ),
    _ItemInfo('images/product_view_unknow.png', 'SMART IR', '/smart_ir'),
    _ItemInfo('images/product_view_sensor.png', 'SENSOR', '/sensor'),
    _ItemInfo('images/product_view_pwd_sync.png', 'PWD SYNC', '/pwd_sync'),
    _ItemInfo('images/product_view_switch.png', 'SWITCH', '/switch'),
    _ItemInfo('images/product_view_va.png', 'VA', '/va'),
  ];
  bool _vpnValid = true;
  bool _vpnState = false;
  MaterialColor _switchActiveTrackColor = Colors.purple;

  String _gridName(AppLocalizations l10n, String name) {
    switch (name) {
      case 'MLX90640':
        return l10n.gridMlx90640;
      case 'REMOTE SW':
        return l10n.gridRemoteSwitch;
      case 'VOICE LED':
        return l10n.gridVoiceLed;
      case 'BUTTON LED':
        return l10n.gridButtonLed;
      case 'SMART IR':
        return l10n.gridSmartIr;
      case 'SENSOR':
        return l10n.gridSensor;
      case 'PWD SYNC':
        return l10n.gridPwdSync;
      case 'SWITCH':
        return l10n.gridSwitch;
      case 'VA':
        return l10n.gridVa;
      default:
        return name;
    }
  }

  Widget _generateItem(AppLocalizations l10n, int index) {
    return InkWell(
      onTap: () {
        /* Routing Jump */
        Navigator.pushNamed(
          context,
          _itemList[index].page,
          // arguments: {'name': xxx, 'id': xxx},
        );
      },
      child: Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: Colors.amber,
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: Colors.amber.withOpacity(0.2),
              offset: const Offset(0, 0),
              blurRadius: 3,
              spreadRadius: 2,
            ),
          ],
        ),
        child: Column(
          children: <Widget>[
            ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(8),
              ),
              child: Image.asset(_itemList[index].icon, fit: BoxFit.cover),
            ),
            Text(_gridName(l10n, _itemList[index].name),
                style: TextStyle(fontSize: 12)),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    VPNCtrl.init(() {
      if (mounted) {
        setState(() {
          _vpnValid = VPNCtrl.configValid;
          _vpnState = VPNCtrl.connected;
          _switchActiveTrackColor = _vpnState ? Colors.green : Colors.purple;
        });
      }
    });
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    final AppLocalizations l10n = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.homeTitle),
        actions: [
          Visibility(
            visible: _vpnValid,
            child: Transform.scale(
              scale: 0.8,
              child: Switch(
                activeTrackColor: _switchActiveTrackColor,
                value: _vpnState,
                onChanged: (value) {
                  if (_vpnState) {
                    VPNCtrl.disconnect();
                  } else {
                    VPNCtrl.connect().then((granted) {
                      if (granted == false) setState(() => _vpnState = false);
                    });
                  }
                  setState(() {
                    _vpnState = value;
                  });
                },
              ),
            ),
          ),
        ],
      ),
      body: GridView.builder(
        itemCount: _itemList.length,
        padding: const EdgeInsets.fromLTRB(12, 20, 12, 12),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 150.0,
          mainAxisSpacing: 10.0,
          crossAxisSpacing: 10.0,
          childAspectRatio: 0.85,
        ),
        itemBuilder: (context, index) => _generateItem(l10n, index),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () {
          Navigator.pushNamed(context, '/settings');
        },
        tooltip: l10n.settings,
        child: const Icon(Icons.build),
      ),
    );
  }
}
