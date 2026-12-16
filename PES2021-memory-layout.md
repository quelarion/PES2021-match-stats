# Game memory layout (PES 2021, Sider 7.3.2)

This is an overview of how the match data is organised in game memory. This has been tested with the Steam version of PES2021. Modded .exe are likely to use the same pattern.

Credits: this work is based on previous research on the PES2017 memory structure [implyingrigged.com](https://implyingrigged.info/wiki/SEN%3AP-AI/Game_Memory_Layout/PES2017) and on work by **Yopen71** from the evoweb.uk forums.

## Memory structure
- The game stores the home and away team rosters, consisting of 40 player slots.
- I could not find a reliable pointer to team rosters. The best alternative is read the team ID from context, find out what players are assigned to that team from playerAssignment.bin, then search memory for those IDs arranged with the right stride.

Each team block is organised as:
```
Team block (one per team, 40 slots)
└── Player slot (0x2134 bytes, one per roster position)
    ├── Player ID
    ├── Stat arrays (each stat is counted by 9 values, one per 15-minutes match-period)
    ├── Match status variables (position, minutes in and off, etc.)
    ├── Position ticker (counting player position in each of the 140 pitch areas)
    └── Some cumulative stats (distance covered, dribbled, pass distance, etc.)    
```

## Team block

- 40 slots, each 0x2134 bytes, so the team block is 340,000 bytes.
- Slot 0 to 39 cover the whole squad. Empty slots have the "minute on" variable set to 0xFF.
- The away block sits at a fixed offset from the home block (0x59650). 
- The search window between 0x7FF4A0000000 and 0x7FF500000000 seems to always find a match.
- Team names and IDs are not in memory. They come from the bin files.
- Players are sorted in the same order as in playerAssignment.bin (or equivalent from the EDIT file)

## Player slot

- Offsets are from the start of the slot.
- Period stats are split in 9 period blocks: 1 to 8 are 15-minute slices of the match clock. Block 9 holds penalty shootout values.

| variable | offset | type | note |
| --- | --- | --- | --- |
| player ID | 0x4 | 4 byte |  |
| goals | 0x8 | 4 byte (9 uint32) | includes penalty shootouts |
| own goals | 0x2C | 4 byte (9 uint32) |  |
| free kick goal | 0x50 | 4 byte (9 uint32) |  |
| penalty goal | 0x74 | 4 byte (9 uint32) | only during the match, no penalty shootouts |
| assists | 0x98 | 4 byte (9 uint32) |  |
| chances created | 0xBC | 4 byte (9 uint32) | potential assist, last pass before an attempted shot |
| shots attempted | 0xE0 | 4 byte (9 uint32) | includes penalty shootouts |
|  | 0x104 | 4 byte (9 uint32) |  |
|  | 0x128 | 4 byte (9 uint32) |  |
| headed shots | 0x14C | 4 byte (9 uint32) |  |
| shots with strong foot | 0x170 | 4 byte (9 uint32) | includes penalty shootouts |
| shots with weak foot | 0x194 | 4 byte (9 uint32) |  |
| ? goals caused (including own goals?) | 0x1B8 | 4 byte (9 uint32) | includes penalty shootouts |
|  | 0x1DC | 4 byte (9 uint32) |  |
|  | 0x200 | 4 byte (9 uint32) |  |
|  | 0x224 | 4 byte (9 uint32) |  |
|  | 0x248 | 4 byte (9 uint32) |  |
| shots on target | 0x26C | 4 byte (9 uint32) | includes penalty shootouts |
|  | 0x290 | 4 byte (9 uint32) |  |
| shots from inside the box | 0x2B4 | 4 byte (9 uint32) | includes penalty shootouts |
| free kick shots | 0x2D8 | 4 byte (9 uint32) |  |
| penalty shots | 0x2FC | 4 byte (9 uint32) |  |
| all attempted passes | 0x320 | 4 byte (9 uint32) |  |
| all completed passes | 0x344 | 4 byte (9 uint32) | updated on sender side at reception |
| attempted short passes | 0x368 | 4 byte (9 uint32) |  |
| completed short passes | 0x38C | 4 byte (9 uint32) |  |
| attempted through ball | 0x3B0 | 4 byte (9 uint32) |  |
| completed through ball | 0x3D4 | 4 byte (9 uint32) |  |
| attempted long passes | 0x3F8 | 4 byte (9 uint32) |  |
| completed long passes | 0x41C | 4 byte (9 uint32) |  |
| attempted crosses | 0x440 | 4 byte (9 uint32) |  |
| completed crosses | 0x464 | 4 byte (9 uint32) |  |
| Pass type: low, attempted | 0x488 | 4 byte (9 uint32) |  |
| Pass type: low, completed | 0x4AC | 4 byte (9 uint32) |  |
| Pass type: high, attempted | 0x4D0 | 4 byte (9 uint32) |  |
| Pass type: high, completed | 0x4F4 | 4 byte (9 uint32) |  |
| Pass type: of which low through, attempted | 0x518 | 4 byte (9 uint32) |  |
| Pass type: of which low through, completed | 0x53C | 4 byte (9 uint32) |  |
| Pass type: of which high through, attempted | 0x560 | 4 byte (9 uint32) |  |
| Pass type: of which high through, completed | 0x584 | 4 byte (9 uint32) |  |
| Pass direction: forward, attempted | 0x5A8 | 4 byte (9 uint32) |  |
| Pass direction: forward, completed | 0x5CC | 4 byte (9 uint32) |  |
| Pass direction: lateral, attempted | 0x5F0 | 4 byte (9 uint32) |  |
| Pass direction: lateral, completed | 0x614 | 4 byte (9 uint32) |  |
| Pass direction: backward, attempted | 0x638 | 4 byte (9 uint32) |  |
| Pass direction: backward, completed | 0x65C | 4 byte (9 uint32) |  |
|  | 0x680 | 4 byte (9 uint32) |  |
|  | 0x6A4 | 4 byte (9 uint32) |  |
|  | 0x6C8 | 4 byte (9 uint32) |  |
| attempted tackles | 0x6EC | 4 byte (9 uint32) |  |
| successful tackles | 0x710 | 4 byte (9 uint32) |  |
|  | 0x734 | 4 byte (9 uint32) | Always <= than successful tackles |
|  | 0x758 | 4 byte (9 uint32) | Mostly 0 |
|  | 0x77C | 4 byte (9 uint32) | Always <= than attempted tackles |
| clearances | 0x7A0 | 4 byte (9 uint32) |  |
| fouls | 0x7C4 | 4 byte (9 uint32) |  |
| offside | 0x7E8 | 4 byte (9 uint32) |  |
| yellow cards | 0x80C | 4 byte (9 uint32) |  |
| red cards | 0x830 | 4 byte (9 uint32) |  |
|  | 0x854 | 4 byte (9 uint32) |  |
|  | 0x878 | 4 byte (9 uint32) |  |
| free kicks | 0x89C | 4 byte (9 uint32) |  |
|  | 0x8C0 | 4 byte (9 uint32) |  |
| corner kicks | 0x8E4 | 4 byte (9 uint32) |  |
|  | 0x908 | 4 byte (9 uint32) | All 0? |
| ? high/low passes attempted | 0x92C | 4 byte (9 uint32) | ticks at outgoing passes, but not 1st touch |
| ? high/low passes attempted | 0x950 | 4 byte (9 uint32) | ticks at outgoing passes, but not 1st touch |
| touch in | 0x974 | 4 byte (9 uint32) | ticks when a player touches the ball for the first time |
| ? some touches | 0x998 | 4 byte (9 uint32) | ticks at outgoing ball actions, including 1st touch |
| ? high/low passes + set pieces attempted | 0x9BC | 4 byte (9 uint32) | ticks at outgoing ball actions, including 1st touch |
| ? ticker, ball action related | 0x9E0 | 4 byte (9 uint32) | written when let go fo the ball, proportional to time with the ball |
| ? incoming attempted passes | 0xA04 | 4 byte (9 uint32) | counts passes that target this player |
| ? incoming completed passes | 0xA28 | 4 byte (9 uint32) | counts passes that arrived at this player |
| ? some incoming passes received | 0xA4C | 4 byte (9 uint32) | a subset of the one above? |
|  | 0xA70 | 4 byte (9 uint32) |  |
| ? attempted aerial duels | 0xA94 | 4 byte (9 uint32) |  |
| ? successful aerial duels | 0xAB8 | 4 byte (9 uint32) |  |
| balls won | 0xADC | 4 byte (9 uint32) | symmetric to balls lost team-wise, tackles won + intercepts + ? |
| interceptions | 0xB00 | 4 byte (9 uint32) | includes intercepted passes and interceptions resulting in a won chase |
| ? short pass interceptions | 0xB24 | 4 byte (9 uint32) |  |
|  | 0xB48 | 4 byte (9 uint32) |  |
|  | 0xB6C | 4 byte (9 uint32) |  |
|  | 0xB90 | 4 byte (9 uint32) |  |
|  | 0xBB4 | 4 byte (9 uint32) |  |
|  | 0xBD8 | 4 byte (9 uint32) |  |
|  | 0xBFC | 4 byte (9 uint32) |  |
|  | 0xC20 | 4 byte (9 uint32) |  |
|  | 0xC44 | 4 byte (9 uint32) |  |
|  | 0xC68 | 4 byte (9 uint32) |  |
| balls lost | 0xC8C | 4 byte (9 uint32) | symmetric to balls won team-wise |
| ? lost tackles | 0xCB0 | 4 byte (9 uint32) |  |
|  | 0xCD4 | 4 byte (9 uint32) |  |
|  | 0xCF8 | 4 byte (9 uint32) |  |
|  | 0xD1C | 4 byte (9 uint32) |  |
| ? lost ball / short passes made that were intercepted | 0xD40 | 4 byte (9 uint32) |  |
| ? lost ball / short passes made that were intercepted | 0xD64 | 4 byte (9 uint32) |  |
|  | 0xD88 | 4 byte (9 uint32) |  |
|  | 0xDAC | 4 byte (9 uint32) |  |
|  | 0xDD0 | 4 byte (9 uint32) |  |
|  | 0xDF4 | 4 byte (9 uint32) |  |
|  | 0xE18 | 4 byte (9 uint32) |  |
|  | 0xE3C | 4 byte (9 uint32) |  |
|  | 0xE60 | 4 byte (9 uint32) |  |
|  | 0xE84 | 4 byte (9 uint32) |  |
|  | 0xEA8 | 4 byte (9 uint32) |  |
|  | 0xECC | 4 byte (9 uint32) |  |
|  | 0xEF0 | 4 byte (9 uint32) |  |
|  | 0xF14 | 4 byte (9 uint32) |  |
|  | 0xF38 | 4 byte (9 uint32) |  |
|  | 0xF5C | 4 byte (9 uint32) |  |
|  | 0xF80 | 4 byte (9 uint32) |  |
|  | 0xFA4 | 4 byte (9 uint32) |  |
|  | 0xFC8 | 4 byte (9 uint32) |  |
|  | 0xFEC | 4 byte (9 uint32) |  |
|  | 0x1010 | 4 byte (9 uint32) |  |
|  | 0x1034 | 4 byte (9 uint32) |  |
|  | 0x1058 | 4 byte (9 uint32) |  |
|  | 0x107C | 4 byte (9 uint32) |  |
|  | 0x10A0 | 4 byte (9 uint32) |  |
|  | 0x10C4 | 4 byte (9 uint32) |  |
| ? some shot related stat | 0x10E8 | 4 byte (9 uint32) | volley shots made, off target, goal kick |
|  | 0x110C | 4 byte (9 uint32) |  |
|  | 0x1130 | 4 byte (9 uint32) |  |
|  | 0x1154 | 4 byte (9 uint32) |  |
|  | 0x1178 | 4 byte (9 uint32) |  |
|  | 0x119C | 4 byte (9 uint32) |  |
|  | 0x11C0 | 4 byte (9 uint32) |  |
|  | 0x11E4 | 4 byte (9 uint32) |  |
|  | 0x1208 | 4 byte (9 uint32) |  |
|  | 0x122C | 4 byte (9 uint32) |  |
|  | 0x1250 | 4 byte (9 uint32) |  |
| ? GK stat: +1 on a saved penalty, +1 on a conceded penalty | 0x1274 | 4 byte (9 uint32) |  |
| ? GK stat: +1 on a saved penalty, +1 on a conceded penalty | 0x1298 | 4 byte (9 uint32) |  |
| saves | 0x12BC | 4 byte (9 uint32) |  |
| ? saves of shots from inside the box | 0x12E0 | 4 byte (9 uint32) | +1 on saved penalty |
| raw possession var 1 | 0x1304 | 4 byte (9 uint32) | Ticks +50/cpu-second for multiple players in the team in possession |
| raw possession var 2 | 0x1328 | 4 byte (9 uint32) | but not necessarily for all of them, or the player in possession |
| raw possession var 3 | 0x134C | 4 byte (9 uint32) | some players tick slower for some reason |
| raw possession var 4 | 0x1370 | 4 byte (9 uint32) |  |
| raw possession var 5 | 0x1394 | 4 byte (9 uint32) |  |
| raw possession var 6 | 0x13B8 | 4 byte (9 uint32) |  |
| raw possession var 7 | 0x13DC | 4 byte (9 uint32) |  |
|  | 0x1400 | 4 byte (9 uint32) |  |
|  | 0x1424 | 4 byte (9 uint32) |  |
|  | 0x1448 | 4 byte (9 uint32) |  |
|  | 0x146C | 4 byte (9 uint32) |  |
|  | 0x1490 | 4 byte (9 uint32) |  |
|  | 0x14B4 | 4 byte (9 uint32) |  |
|  | 0x14D8 | 4 byte (9 uint32) |  |
|  | 0x14FC | 4 byte (9 uint32) |  |
|  | 0x1520 | 4 byte (9 uint32) |  |
|  | 0x1544 | 4 byte (9 uint32) |  |
|  | 0x1568 | 4 byte (9 uint32) |  |
| ? all pass interceptions | 0x158C | 4 byte (9 uint32) |  |
|  | 0x15B0 | 4 byte (9 uint32) |  |
|  | 0x15D4 | 4 byte (9 uint32) |  |
|  | 0x15F8 | 4 byte (9 uint32) |  |
|  | 0x161C | 4 byte (9 uint32) |  |
|  | 0x1640 | 4 byte (9 uint32) |  |
|  | 0x1664 | 4 byte (9 uint32) |  |
|  | 0x1688 | 4 byte (9 uint32) |  |
|  | 0x16AC | 4 byte (9 uint32) |  |
|  | 0x16D0 | 4 byte (9 uint32) |  |
|  | 0x16F4 | 4 byte (9 uint32) |  |
|  | 0x1718 | 4 byte (9 uint32) |  |
|  | 0x173C | 4 byte (9 uint32) |  |
|  | 0x1760 | 4 byte (9 uint32) |  |
|  | 0x1784 | 4 byte (9 uint32) |  |
|  | 0x17A8 | 4 byte (9 uint32) |  |
|  | 0x17CC | 4 byte (9 uint32) |  |
|  | 0x17F0 | 4 byte (9 uint32) |  |
|  | 0x1814 | 4 byte (9 uint32) |  |
|  | 0x1838 | 4 byte (9 uint32) |  |
| average speed | 0x185C | 4 byte (9 uint32) | might be non-linear, ~71.5 per km/h |
|  | 0x1880 | 4 byte (9 uint32) |  |
|  | 0x18A4 | 4 byte (9 uint32) |  |
|  | 0x18C8 | 4 byte (9 uint32) |  |
| minute on | 0x18EC | 1 byte (uint8) | 255 for benched players, 0 for starting 11 |
| minute off | 0x18ED | 1 byte (uint8) | ticks with game clock, 255 for benched players |
|  | 0x18EE | 1 byte (uint8) | All 0 |
|  | 0x18EF | 1 byte (uint8) | All 0 |
| Substitution value | 0x18F0 | uint8 |  |
|  | 0x18F1 | uint8 | All 0 |
|  | 0x18F2 | uint8 | All 0 |
|  | 0x18F3 | uint8 | All 0 |
| ?Substitution value | 0x18F4 | uint8 | Like 18F0? |
|  | 0x18F5 | uint8 | All 0 |
|  | 0x18F6 | uint8 | All 0 |
|  | 0x18F7 | uint8 | All 0 |
| Current Playing Position | 0x18F8 | uint8 | 0-12, benched are set to 13 |
|  | 0x18F9 | uint8 | All 0 |
|  | 0x18FA | uint8 | All 0 |
|  | 0x18FB | uint8 | All 0 |
| Time played in position | 0x18FC | 13 uint32 | counters for each of the 13 game positions, ~50/cpu-second |
|  | 0x1930 | uint16 |  |
| captain | 0x1932 | uint8 |  |
| starting 11 | 0x1933 | uint8 |  |
| rating | 0x1934 | float32 |  |
| player position ticker | 0x1938 | 140 uint32 | 14x10 counters, 1 tick per cpu-second |
| time on pitch | 0x1B68 | uint32 | 1 tick per cpu-second |
|  | 0x1B6C | float32 |  |
|  | 0x1B70 | uint32 |  |
|  | 0x1B74 | uint32 |  |
|  | 0x1B78 | uint32 |  |
|  | 0x1B7C | uint32 |  |
|  | 0x1B80 | uint32 |  |
|  | 0x1B84 | uint32 |  |
| Stamina | 0x1B88 | uint32 | starts at 100 at game start |
| Total Distance Covered | 0x1B8C | float32 | in the order of 2km for a 12m game |
| Distance dribbled | 0x1B90 | float32 | confirmed from game stats |
| Total Pass Distance | 0x1B94 | float32 | in the order of 100s of metres for a 12m game |
|  | 0x1B98 | uint32 |  |
|  | 0x1B9C | uint32 |  |
|  | 0x1BA0 | uint32 |  |
|  | 0x1BA4 | uint32 |  |
|  | 0x1BA8 | uint32 |  |
|  | 0x1BAC | uint32 |  |
|  | 0x1BB0 | uint32 |  |
|  | 0x1BB4 | uint32 |  |
|  | 0x1BB8 | uint32 |  |
|  | 0x1BBC | uint32 |  |
|  | 0x1BC0 | uint32 |  |
|  | 0x1BC4 | uint32 |  |
|  | 0x1BC8 | uint32 |  |
|  | 0x1BCC | uint32 |  |
|  | 0x1BD0 | uint32 |  |
|  | 0x1BD4 | uint32 |  |
|  | 0x1BD8 | uint32 |  |
|  | 0x1BDC | uint32 |  |
|  | 0x1BE0 | uint32 |  |
|  | 0x1BE4 | uint32 |  |
|  | 0x1BE8 | uint32 |  |
|  | 0x1BEC | uint32 |  |
|  | 0x1BF0 | uint32 |  |
|  | 0x1BF4 | uint32 |  |
|  | 0x1BF8 | uint32 |  |
|  | 0x1BFC | float32 |  |
|  | 0x1C00 | float32 |  |
|  | 0x1C04 | float32 |  |
| NEXT BLOCK | 0x2138 |  |  |
