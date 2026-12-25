#!/bin/bash
port=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
unit_flags=(-std=c++20 -O1 -fobjc-arc -Wall -Wextra -DPORT_MS_ABI= -mmacosx-version-min=13.0 -framework Foundation
  -framework Metal)
game_flags=(-std=c++17 -O1 -fno-exceptions -fno-rtti -fno-strict-aliasing -fwrapv -mmacosx-version-min=13.0
  -DHALO3_64BIT=1 -include "$port/sdk/runtime/port_abi.h" -I"$port/../third_party")
