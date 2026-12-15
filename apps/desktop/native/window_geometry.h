#ifndef NEXDESK_WINDOW_GEOMETRY_H_
#define NEXDESK_WINDOW_GEOMETRY_H_

#include <algorithm>

namespace nexdesk {

enum class WindowRole { Main, SessionDeck, FileDeck, Wall, HostNotice };
constexpr int kSessionTitleHeight = 38;

struct WindowSpec {
  const char* name;
  int width, height;
  int min_width, min_height;
  int max_width, max_height;
  bool allow_maximize;
};

constexpr WindowSpec SpecFor(WindowRole role) {
  switch (role) {
    case WindowRole::Main:
      return {"Main", 1000, 650, 880, 580, 1160, 740, false};
    case WindowRole::SessionDeck:
      return {"SessionDeck", 1280, 720 + kSessionTitleHeight, 640, 400, 0, 0, true};
    case WindowRole::FileDeck:
      return {"FileDeck", 1040, 680, 740, 500, 0, 0, true};
    case WindowRole::Wall:
      return {"WallBounds", 1280, 760, 720, 460, 0, 0, true};
    default:
      return {"HostNotice", 356, 0, 0, 0, 0, 0, false};
  }
}

// Coordinates are logical pixels relative to the selected work area's origin.
struct WindowBounds {
  int x, y, width, height;
  bool maximized;
};

inline int WorkLimit(int length) {
  return std::max(1, length * 9 / 10);
}

inline int SessionUnit(int available_w, int available_h) {
  constexpr int max_unit = SpecFor(WindowRole::SessionDeck).width / 16;
  return std::max(1, std::min({max_unit, available_w / 16,
                               (available_h - kSessionTitleHeight) / 9}));
}

inline WindowSpec LimitsFor(WindowRole role, int work_width, int work_height) {
  auto spec = SpecFor(role);
  int available_w = WorkLimit(work_width), available_h = WorkLimit(work_height);
  if (role == WindowRole::SessionDeck &&
      (available_w < spec.min_width || available_h < spec.min_height)) {
    const auto unit = SessionUnit(available_w, available_h);
    available_w = std::min(available_w, 16 * unit);
    available_h = std::min(available_h, 9 * unit + kSessionTitleHeight);
  }
  spec.min_width = std::min(available_w, spec.min_width);
  spec.min_height = std::min(available_h, spec.min_height);
  return spec;
}

inline WindowBounds InitialBounds(WindowRole role, int work_width, int work_height,
                                  const WindowBounds* saved = nullptr) {
  const auto spec = LimitsFor(role, work_width, work_height);
  const int available_w = WorkLimit(work_width);
  const int available_h = WorkLimit(work_height);
  const bool restore = saved && saved->width > 0 && saved->height > 0;
  int width = restore ? saved->width : spec.width;
  int height = restore ? saved->height : spec.height;
  if (!restore && role == WindowRole::SessionDeck) {
    // Only the picture scales. The title strip keeps its logical height.
    const int unit = SessionUnit(available_w, available_h);
    width = 16 * unit;
    height = 9 * unit + kSessionTitleHeight;
    if (height < spec.min_height) {
      // 640x400 is two pixels taller than a 640x360 picture plus the strip.
      width = (spec.min_height - kSessionTitleHeight) * 16 / 9;
    }
  }
  auto fit = [](int size, int minimum, int maximum, int available) {
    if (maximum > 0) available = std::min(available, maximum);
    return std::min(available, std::max(minimum, size));
  };
  width = fit(width, spec.min_width, spec.max_width, available_w);
  height = fit(height, spec.min_height, spec.max_height, available_h);
  const int right = work_width - width, bottom = work_height - height;
  return {restore ? std::max(0, std::min(saved->x, right)) : right / 2,
          restore ? std::max(0, std::min(saved->y, bottom)) : bottom / 2,
          width, height, restore && spec.allow_maximize && saved->maximized};
}

}  // namespace nexdesk

#endif  // NEXDESK_WINDOW_GEOMETRY_H_
