import 'package:flutter_test/flutter_test.dart';
import 'package:twinsill_desktop/devices/device_identity.dart';
import 'package:twinsill_desktop/devices/lan_discovery.dart';
import 'package:twinsill_desktop/lan/native_desktop.dart';
import 'package:twinsill_desktop/ui/components/nd_icons.dart';

void main() {
  RecentDevice directory(String label, {String? name}) =>
      RecentDevice.fromDirectory({
        'device': '471572429',
        'origin': 'https://example.test',
        'label': label,
        'host_name': name,
        'host_os': ' Linux ',
      });

  test('manual alias wins, but the latest computer name stays available', () {
    final saved = directory('  设计工作站  ', name: 'OLD');
    final display = DeviceDisplayInfo.resolve(
      saved,
      discoveredName: 'NEARBY',
      discoveredOs: 'windows',
      liveHostName: ' Studio ',
      liveOs: 'MACOS',
    );
    expect(display.title, '设计工作站');
    expect(display.manualAlias, '设计工作站');
    expect(display.hostName, 'Studio');
    expect(display.subtitleCode, '471 572 429');
    expect(display.os, 'macos');
    expect(saved.label, '  设计工作站  ');
    final automatic = directory('471572429', name: '  Office-PC ');
    final nearby = DeviceDisplayInfo.resolve(
      automatic,
      discoveredName: 'NEARBY',
      discoveredOs: 'Windows',
      liveHostName: '471 572 429',
    );
    expect(nearby.title, 'NEARBY');
    expect(nearby.os, 'windows');
    expect(DeviceDisplayInfo.resolve(automatic).title, 'Office-PC');
    expect(DeviceDisplayInfo.resolve(automatic).os, 'linux');
  });

  test(
    'raw IDs, endpoint labels and formatted aliases never create a second code',
    () {
      for (final label in [
        '',
        '471572429',
        '471 572 429',
        directory('').endpoint,
      ]) {
        final display = DeviceDisplayInfo.resolve(
          directory(label, name: label),
        );
        expect(display.hasName, isFalse);
        expect(display.manualAlias, isNull);
        expect(display.hostName, isNull);
        expect(display.title, '471 572 429');
        expect(display.subtitleCode, isNull);
        expect(display.isLan, isFalse);
      }
      final lan = RecentDevice.fromJson({
        'endpoint': '192.168.2.9:53980',
        'address': '192.168.2.9',
        'port': 53980,
        'label': '192.168.2.9',
        'host_name': '  ',
        'host_os': '',
      });
      expect(lan.hostName, isNull);
      expect(lan.hostOs, isNull);
      expect(DeviceDisplayInfo.resolve(lan).title, lan.endpoint);
      expect(DeviceDisplayInfo.resolve(lan).subtitleCode, isNull);
      const peer = DiscoveredLanDevice(
        '192.168.2.9',
        53980,
        'Twinsill-12345678',
        'macos',
        '1.0.0',
      );
      expect(peer.asTarget().hostName, peer.label);
      expect(peer.asTarget().hostOs, 'macos');
      final live = DeviceDisplayInfo.resolve(
        peer.asTarget(),
        liveHostName: 'MacBook',
      );
      expect(live.title, 'MacBook');
      expect(live.subtitleCode, peer.endpoint);
      expect(live.isLan, isTrue);
    },
  );

  test('desktop snapshots detect name-only changes and preserve legacy OS', () {
    DesktopInfo snapshot(String? name) => DesktopInfo.fromJson({
      'desktop': {'host_name': name, 'os': 'windows'},
    });
    expect(snapshot(' ').hostName, isNull);
    expect(snapshot(null).remoteOs, 'Windows');
    expect(snapshot(' a ').matches(snapshot('a')), isTrue);
    expect(snapshot('a').matches(snapshot('b')), isFalse);
    expect(
      DesktopInfo.fromJson({
        'desktop': {'host_os': ' LINUX '},
      }).remoteOs,
      'Linux',
    );
  });

  test('OS codes are normalized for both badges and offline avatars', () {
    for (final (input, os, label, glyph) in [
      (' WINDOWS ', 'windows', 'Windows', NdGlyph.windows),
      ('macOS', 'macos', 'macOS', NdGlyph.laptop),
      ('LiNuX', 'linux', 'Linux', NdGlyph.terminal),
    ]) {
      expect(normalizeDeviceOs(input), os);
      expect(deviceOsLabel(input), label);
      expect(deviceOsGlyph(input, lan: true), glyph);
    }
    expect(normalizeDeviceOs('other'), isNull);
    expect(deviceOsLabel(null), isNull);
    expect(deviceOsGlyph(null), NdGlyph.desktop);
    expect(deviceOsGlyph('other', lan: true), NdGlyph.lan);
  });
}
