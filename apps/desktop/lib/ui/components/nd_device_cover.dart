import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../devices/device_identity.dart';
import '../../settings/workspace_preferences.dart';
import '../theme/nd_theme.dart';
import 'nd_badge.dart';
import 'nd_icons.dart';

class NdDeviceCoverScope extends InheritedWidget {
  const NdDeviceCoverScope({
    super.key,
    required this.style,
    required super.child,
  });

  final DeviceCoverStyle style;

  static DeviceCoverStyle of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NdDeviceCoverScope>()?.style ??
      DeviceCoverStyle.soft;

  @override
  bool updateShouldNotify(NdDeviceCoverScope oldWidget) =>
      oldWidget.style != style;
}

/// The artwork is drawn from the desktop glyphs, including when offline.
class NdDeviceCover extends StatelessWidget {
  const NdDeviceCover({
    super.key,
    required this.os,
    required this.isLan,
    required this.online,
    required this.height,
    required this.statusLabel,
    required this.statusTone,
    this.topTrailing,
    this.style,
  });

  final String? os;
  final bool isLan;
  final bool? online;
  final double height;
  final String statusLabel;
  final NdBadgeTone statusTone;
  final Widget? topTrailing;
  final DeviceCoverStyle? style;

  (Color, Color, Color) _slateColors(bool dark) =>
      switch ((dark, online == false, normalizeDeviceOs(os))) {
        (false, true, _) => (
          const Color(0xFF5C6470),
          const Color(0xFF474F5B),
          const Color(0xFFF8FAFC).withValues(alpha: .92),
        ),
        (true, true, _) => (
          const Color(0xFF343B46),
          const Color(0xFF272D36),
          const Color(0xFFE2E8F0).withValues(alpha: .86),
        ),
        (_, _, 'windows') => const (
          Color(0xFF1E3A5F),
          Color(0xFF172A46),
          Color(0xFFFFFFFF),
        ),
        (_, _, 'macos') => const (
          Color(0xFF334155),
          Color(0xFF1E293B),
          Color(0xFFF8FAFC),
        ),
        (_, _, 'linux') => const (
          Color(0xFF11423B),
          Color(0xFF0B2E29),
          Color(0xFFECFDF5),
        ),
        _ => const (Color(0xFF273449), Color(0xFF1A2332), Color(0xFFF1F5F9)),
      };

  (Color, Color, Color) _softColors(bool dark) =>
      switch ((dark, online == false, normalizeDeviceOs(os))) {
        (false, true, _) => const (
          Color(0xFFF5F7FA),
          Color(0xFFEAEEF4),
          Color(0xFF64748B),
        ),
        (false, _, 'windows') => const (
          Color(0xFFEDF4FF),
          Color(0xFFDCEBFF),
          Color(0xFF2563EB),
        ),
        (false, _, 'macos') => const (
          Color(0xFFF4F5F8),
          Color(0xFFE5E9F1),
          Color(0xFF334155),
        ),
        (false, _, 'linux') => const (
          Color(0xFFEDF9F4),
          Color(0xFFDBF1E8),
          Color(0xFF0F766E),
        ),
        (false, _, _) => const (
          Color(0xFFF1F5FB),
          Color(0xFFE5ECF7),
          Color(0xFF475569),
        ),
        (true, true, _) => const (
          Color(0xFF1B1F26),
          Color(0xFF222730),
          Color(0xFF8E97A8),
        ),
        (true, _, 'windows') => const (
          Color(0xFF16243D),
          Color(0xFF1C3152),
          Color(0xFF60A5FA),
        ),
        (true, _, 'macos') => const (
          Color(0xFF22252D),
          Color(0xFF2B313D),
          Color(0xFFCBD5E1),
        ),
        (true, _, 'linux') => const (
          Color(0xFF142922),
          Color(0xFF1C3A30),
          Color(0xFF34D399),
        ),
        (true, _, _) => const (
          Color(0xFF1D232E),
          Color(0xFF252C38),
          Color(0xFF94A3B8),
        ),
      };

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final slate =
        (style ?? NdDeviceCoverScope.of(context)) == DeviceCoverStyle.slate;
    final (start, end, ink) = slate
        ? _slateColors(p.isDark)
        : _softColors(p.isDark);
    final glyph = deviceOsGlyph(os, lan: isLan);
    final label = deviceOsLabel(os) ?? (isLan ? '局域网' : '远程设备');
    final color = !slate && online == false ? ink.withValues(alpha: .9) : ink;
    return Container(
      height: height,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [start, end],
        ),
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: ClipRect(
        child: LayoutBuilder(
          builder: (context, bounds) {
            // Move the mark below the badges when the corners need the same space.
            final mini = height <= 52;
            final largeText = MediaQuery.textScalerOf(context).scale(15) > 18;
            final narrow = bounds.maxWidth < (height >= 70 ? 304 : 230);
            return Stack(
              alignment: Alignment.center,
              children: [
                Positioned(
                  bottom: -19,
                  right: -12,
                  child: IgnorePointer(
                    child: Transform.rotate(
                      angle: -.17,
                      child: NdIcon(
                        glyph,
                        size: height + 30,
                        color: slate
                            ? Colors.white.withValues(alpha: .085)
                            : ink.withValues(alpha: p.isDark ? .07 : .06),
                      ),
                    ),
                  ),
                ),
                Positioned.fill(
                  top: largeText
                      ? 31
                      : narrow
                      ? 24
                      : 0,
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6,
                        children: [
                          NdIcon(glyph, size: mini ? 14 : 18, color: color),
                          Text(
                            label,
                            style: NdTextStyle.heading.copyWith(
                              fontSize: mini ? 12 : 15,
                              height: 1.2,
                              color: color,
                              letterSpacing: -.2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 9,
                  right: 9,
                  top: 5,
                  height: 28,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: NdDeviceTag(
                          statusLabel,
                          tone: statusTone,
                          highContrast: slate,
                        ),
                      ),
                      ?topTrailing,
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// A small translucent tag for status or channel information on a cover.
class NdDeviceTag extends StatelessWidget {
  const NdDeviceTag(
    this.label, {
    super.key,
    this.tone,
    this.selected = false,
    this.highContrast,
  });
  final String label;
  final NdBadgeTone? tone;
  final bool selected;
  final bool? highContrast;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final contrast =
        highContrast ??
        NdDeviceCoverScope.of(context) == DeviceCoverStyle.slate;
    final (text, dot) = switch (tone) {
      NdBadgeTone.green => (p.greenText, p.green),
      NdBadgeTone.blue => (p.accentText, p.accent),
      _ => (p.textSecondary, p.iconMuted),
    };
    final radius = BorderRadius.circular(NdRadius.pill);
    final tag = Container(
      height: 21,
      padding: const EdgeInsets.symmetric(horizontal: 7),
      decoration: BoxDecoration(
        color: selected
            ? p.accent
            : contrast
            ? (p.isDark ? const Color(0xBD0F172A) : const Color(0xEBFFFFFF))
            : p.isDark
            ? const Color(0xB80F1218)
            : const Color(0xD6FFFFFF),
        border: Border.all(
          color: selected
              ? p.accent
              : p.isDark
              ? const Color(0x1FFFFFFF)
              : const Color(0x100F172A),
        ),
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: selected
                ? p.accent.withValues(alpha: .24)
                : const Color(0x0D0F172A),
            blurRadius: selected ? 6 : 3,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4,
          children: [
            if (selected)
              NdIcon(NdGlyph.check, size: 12, color: p.accentFg)
            else if (tone != null)
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
              ),
            Text(
              label,
              style: NdTextStyle.tableHeader.copyWith(
                fontSize: 11,
                color: selected ? p.accentFg : text,
              ),
            ),
          ],
        ),
      ),
    );
    if (selected) return tag;
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
        child: tag,
      ),
    );
  }
}

/// Shared frame and identity footer. The foreground stroke never shifts the
/// contents when a card is selected.
class NdDeviceCard extends StatelessWidget {
  const NdDeviceCard({
    super.key,
    required this.cover,
    required this.display,
    required this.actions,
    this.fallback,
    this.compact = false,
    this.hovered = false,
    this.selected = false,
    this.focused = false,
    this.muted = false,
  });
  final NdDeviceCover cover;
  final DeviceDisplayInfo display;
  final String? fallback;
  final Widget actions;
  final bool compact, hovered, selected, focused, muted;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final radius = BorderRadius.circular(NdRadius.lg);
    final subtitle = display.subtitleCode ?? fallback ?? display.channel;
    final title = NdTextStyle.heading.copyWith(height: 1.25, color: p.text);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p.bgCard,
        borderRadius: radius,
        boxShadow: [
          if (selected)
            BoxShadow(
              color: p.accent.withValues(alpha: .14),
              blurRadius: 9,
              spreadRadius: 1,
            )
          else if (!p.isDark)
            BoxShadow(
              color: p.text.withValues(alpha: hovered ? .09 : .035),
              blurRadius: hovered ? 12 : 4,
              offset: Offset(0, hovered ? 3 : 1),
            ),
          if (focused) p.keyboardFocusShadow(true),
        ],
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(
          color: selected
              ? p.accent
              : focused
              ? p.borderFocus
              : hovered
              ? p.borderStrong
              : p.border,
          width: selected ? 1.5 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          cover,
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: 11,
              vertical: compact ? 8 : 9,
            ),
            child: Row(
              spacing: 6,
              children: [
                Expanded(
                  child: Opacity(
                    opacity: muted ? .76 : 1,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2,
                      children: [
                        Tooltip(
                          message: display.title,
                          child: Text(
                            display.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: display.hasName
                                ? title
                                : title.merge(NdTextStyle.tnum),
                          ),
                        ),
                        Tooltip(
                          message: subtitle,
                          child: Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: NdTextStyle.caption
                                .merge(
                                  display.hasName ? NdTextStyle.mono : null,
                                )
                                .copyWith(
                                  fontSize: 11.5,
                                  height: 1.25,
                                  color: p.textSecondary,
                                ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                actions,
              ],
            ),
          ),
        ],
      ),
    );
  }
}
