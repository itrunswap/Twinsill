// Standalone C++14 check for the common Windows and GTK placement rules.
#include "../native/window_geometry.h"

#include <cassert>
#include <cstring>

int main() {
  using nexdesk::InitialBounds;
  using nexdesk::WindowBounds;
  using nexdesk::WindowRole;

  const auto main = InitialBounds(WindowRole::Main, 1920, 1080);
  assert(main.width == 1000 && main.height == 650 && main.x == 460 && main.y == 215);
  const auto files = InitialBounds(WindowRole::FileDeck, 1920, 1080);
  assert(files.width == 1040 && files.height == 680 && files.x == 440 && files.y == 200);
  const auto session = InitialBounds(WindowRole::SessionDeck, 1920, 1080);
  assert(session.width == 1280 && session.height == 758);
  const auto wall = InitialBounds(WindowRole::Wall, 1920, 1080);
  assert(wall.width == 1280 && wall.height == 760 && wall.x == 320 && wall.y == 160);
  const auto wall_spec = nexdesk::SpecFor(WindowRole::Wall);
  assert(std::strcmp(wall_spec.name, "WallBounds") == 0);
  assert(wall_spec.max_width == 0 && wall_spec.max_height == 0 && wall_spec.allow_maximize);

  for (const auto width : {600, 1024, 1366, 1440, 1920}) {
    for (const auto height : {360, 620, 700, 850, 1080}) {
      const auto deck = InitialBounds(WindowRole::SessionDeck, width, height);
      assert(deck.width * 9 == (deck.height - 38) * 16);
      assert(deck.width <= width * 9 / 10 && deck.height <= height * 9 / 10);
      assert(deck.x == (width - deck.width) / 2 && deck.y == (height - deck.height) / 2);
    }
  }

  const WindowBounds huge{-10, 3000, 4800, 2200, true};
  const auto bounded = InitialBounds(WindowRole::Main, 1920, 1080, &huge);
  assert(!bounded.maximized && bounded.width == 1160 && bounded.height == 740);
  assert(bounded.x == 0 && bounded.y == 340);
  const WindowBounds small{30, 50, 100, 100, true};
  const auto wall_min = InitialBounds(WindowRole::Wall, 1920, 1080, &small);
  assert(wall_min.maximized && wall_min.width == 720 && wall_min.height == 460);
  const auto restored = InitialBounds(WindowRole::FileDeck, 1920, 1080, &small);
  assert(restored.maximized && restored.width == 740 && restored.height == 500);
  const WindowBounds arbitrary{20, 35, 900, 802, true};
  const auto resized = InitialBounds(WindowRole::SessionDeck, 1920, 1080, &arbitrary);
  assert(resized.maximized && resized.width == 900 && resized.height == 802);
  assert(resized.x == 20 && resized.y == 35);
  const auto tiny = InitialBounds(WindowRole::Main, 800, 500, &huge);
  assert(tiny.width == 720 && tiny.height == 450);
  const WindowBounds invalid{40, 50, 0, -1, true};
  const auto fallback = InitialBounds(WindowRole::FileDeck, 1920, 1080, &invalid);
  assert(!fallback.maximized && fallback.x == files.x && fallback.y == files.y);
}
