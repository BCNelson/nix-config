# almanac schema design

Status: **adopted** (2026-12-13), catalog version 2 (`catalog/core.json`).

Decisions on the open questions (defaults, revisit any time): the bcachefs cold
tier is a note on sierra's pool for now (no `volume` type); laptops and phones
are `computer` with a role; SMART readings are recorded by agents/by hand (no
exporter yet); the home is the house and its rooms (`kind` already allows
areas, yards and outbuildings). Appliances take `installed` (when/by whom), not
`installable` (which stays for parts that sit inside something).

Scope of this round: **computers** and **the home**. Next: the rest of the home
(utilities, circuits, projects), then **people**. Each area starts from the
questions it must answer; those questions are also the librarian's eval set.

## 1. Rules

These hold for every area, now and later.

### 1.1 Node or field?

A thing is a **node** when it has a life of its own: it can be bought,
replaced, moved between things, fail, carry a warranty, or be referred to from
somewhere else. Otherwise it is a **field** on the node it belongs to.

| Node | Field |
|---|---|
| a drive, a GPU, a furnace, a filter *model* | CPU core count, RAM size, a room's floor |

Decided for computers: **drives and GPUs are nodes**; CPU, RAM, motherboard,
network adapters are fields of the computer.

### 1.2 Assemblies are parts with dated edges

A part is linked to what it sits in with `installed_in` (`part_of` today), and
the edge carries `valid_from`/`valid_to`. Swapping a GPU ends one edge and
starts another, so "when did sierra get its current GPU" and "what was in
romeo in 2025" are graph queries, not notes. The same pattern covers a drive's
membership in a ZFS pool and an appliance's place in a room.

### 1.3 Traits are small and say one thing

`purchasable` is split, because "what product is this" is not "how did I get
it" (a self-built PC has no make or model but was still bought):

| Trait | Means | Fields |
|---|---|---|
| `product` | a manufactured item | make, model, sku, **serial** (identity) |
| `acquired` | it was bought or received | purchased_on, price, currency, vendor→organization, order_number, condition |
| `warrantied` | covered by a warranty | warranty_until, warranty_provider→organization, warranty_terms |
| `located` | has a physical place | location→place, location_detail ("top shelf, left") |
| `installable` | sits inside something else, with history | installed_in→any (dated), installed_on, installed_by→organization/person |
| `maintainable` | needs upkeep | maintenance_interval_days; events maintenance, repair, upgrade, inspection |
| `uses_parts` | takes consumables | edge `uses`→part_model (props: quantity, slot) |
| `tagged` | free tags | tags |

### 1.4 Specs are typed fields in fixed units

Units live in the field name and never vary: `_gb`, `_tb`, `_w`, `_ghz`,
`_mts`, `_in`. Capacities are **as marketed** (decimal TB: a "12 TB" drive is
`capacity_tb = 12`), because that is what labels, receipts and replacements
use. Free-text fields stay for what does not fit (`notes`).

### 1.5 Identity keys

A field can be marked `unique` within its type (`serial`, later `vin`). The
write path refuses a second node with the same value, and `resolve` matches on
it, so "drive ZL2ABC12" finds the drive however it is named.

### 1.6 Parts are the truth; summaries are derived

A computer does not store "storage: 6× 12 TB …" or its GPU's name. Those come
from its parts (and show up in its search card and page). Fields that would
otherwise drift are not stored twice.

### 1.7 Nodes and events

A **node** is a thing that exists and changes (a fridge, a drive, a person, a
trip). An **event** is something that happened to one node at a moment (a
filter change, a drive failure, a sensor reading): typed by the kinds its
node's traits declare, linked to other nodes by role, never pointed at.
Rule for in-between cases: if anything needs to point at it, or it spans time
and has parts, it is a node (a trip, a renovation project); otherwise an event.

### 1.8 Sensors

A sensor is a node (`sensor`); its kinds are extra traits
(`temperature_sensor`, `humidity_sensor`, `power_meter`, `leak_sensor`), each
declaring its reading event with typed fields (`temperature_reading
{value_c}`), so a multi-sensor composes. High-frequency data stays in Home
Assistant / Prometheus (`ha_entity_id`, `prometheus_query`); almanac keeps the
readings worth remembering.

### 1.9 Schema changes are migrations

A catalog change that reshapes existing data (splitting `purchasable`, moving
a field to a node) ships with a **migration**: an SDK script, previewed and
committed as one changeset with a reason, recorded so it runs once. History
shows exactly what the migration did.

## 2. Computers

### 2.1 Questions it must answer

1. What's in sierra (CPU, RAM, GPU, drives)?
2. When did sierra get its current GPU, and what did it have before?
3. Which drives are out of warranty, or will be within 6 months?
4. What's in romeo's `vault` pool, and which drive is in which slot/vdev?
5. Drive with serial X: where is it, what pool, how old?
6. How much raw / usable storage does romeo have?
7. Which machines have 8+ cores / 32 GB+ RAM?
8. Which drives have failed or been replaced, and when?
9. What's the flake host name for romeo (romeo-2)?
10. Where did I buy the B580 and what did it cost?

### 2.2 Types

**computer** = `acquired` + `warrantied` + `located` + `maintainable` + `tagged`, plus `product` for bought-whole machines (laptops, mini PCs)

| Field | Type | Notes |
|---|---|---|
| hostname | string | `romeo` |
| flake_host | string | `romeo-2` (links to nix-config) |
| fqdn | string | `romeo.b.nel.family` |
| role | enum: workstation, server, laptop, sbc, vm, appliance | |
| purpose | string | "NAS, services, Nix builds, local LLMs" |
| form_factor | enum: tower, mini, rack, laptop, sbc | |
| os | string | `NixOS 27.05` |
| motherboard | string | `ASUS PRIME B550-PLUS AC-HES` |
| bios_version | string | |
| cpu_model | string | `AMD Ryzen 9 5900XT` |
| cpu_cores, cpu_threads | integer | |
| cpu_boost_ghz | number | |
| ram_gb | integer | installed, not OS-visible |
| ram_type | enum: DDR3, DDR4, DDR5, LPDDR5 | |
| ram_speed_mts | integer | |
| network | list of string | "Intel I219-V 1GbE" |
| psu | string | |

Derived (not stored): GPUs, drives, pools, total raw storage.

**gpu** = `product` + `acquired` + `warrantied` + `installable` + `tagged`

| Field | Type |
|---|---|
| chip | string (`Navi 23`, `Battlemage G21`) |
| vram_gb | integer |
| pci_id | string (`1002:73ef`) |
| purpose | list of enum: display, llm, encode, gaming, compute |
| slot | string |

**drive** = `product` + `acquired` + `warrantied` + `installable` + `tagged`

| Field | Type |
|---|---|
| media | enum: hdd, ssd |
| interface | enum: sata, sas, nvme, usb |
| capacity_tb | number (marketed) |
| form_factor | enum: 3.5in, 2.5in, m.2-2280, … |
| rpm | integer (hdd) |
| firmware | string |
| status | enum: in_use, spare, failed, retired |
| bay | string (physical slot/label) |

Events: `smart_check` {power_on_hours, reallocated_sectors, pending_sectors, temperature_c, result},
`failure` {symptom, detected_by}, `resilver` {pool, duration_h, result}.

**storage_pool** = `tagged`

| Field | Type |
|---|---|
| kind | enum: zfs, bcachefs, btrfs, mdraid, lvm |
| layout | string (`raidz2`, `mirror`) |
| usable_tb | number |
| encrypted | boolean |
| purpose | string |
| hosted_on | ref computer (edge `hosted_on`) |

Edges: drive `member_of` pool, props {vdev, role: data|spare|cache|log|special}, dated.

### 2.3 Example (romeo, abbreviated)

```
romeo (computer: cpu_model "AMD Ryzen 9 5900XT", ram_gb 96, flake_host "romeo-2")
 ├─ B580 (gpu)  installed_in romeo  [2025-… → ]   purpose [llm]
 ├─ A380 (gpu)  installed_in romeo                purpose [encode]
 ├─ ST12000VN0007 ZL2… (drive) installed_in romeo, member_of vault {vdev raidz1-0}
 │    events: failure 2026-07-…, resilver 2026-07-22
 └─ vault (storage_pool zfs raidz1) hosted_on romeo
```

## 3. Home

### 3.1 Questions it must answer

1. What filter does the furnace take, and when is it next due?
2. When was the water heater installed, by whom, and is it under warranty?
3. Which appliances are in the kitchen?
4. Where's the manual for the dishwasher? (documents)
5. What maintenance is due in the next 30 days?
6. How much did I spend on maintenance for the house last year?
7. Who did the last HVAC service, and how do I reach them?
8. What bulbs / batteries does X take, and where do I buy them?
9. Which appliances are older than 10 years?
10. What's the model number of the fridge (for a part order)?

### 3.2 Types

**place** = `located` + `maintainable` + `tagged` (homes get maintenance too: gutters, roof)

| Field | Type |
|---|---|
| kind | enum: home, room, area, outbuilding, yard, city, country, venue |
| floor | string (`basement`, `1`, `2`) |
| address | string |
| lat, lon | number |

Rooms are `located_in` their home; areas (`under the stairs`) in their room.

**appliance** = `product` + `acquired` + `warrantied` + `located` + `installable` + `maintainable` + `uses_parts` + `tagged`

| Field | Type |
|---|---|
| category | string with suggestions: refrigerator, dishwasher, washer, dryer, furnace, air_conditioner, water_heater, water_softener, range, microwave, … |
| fuel | enum: electric, gas, propane, none |
| power_w | integer |
| capacity | string (`50 gal`, `4.5 cu ft`) |
| manufactured_on | date (from the label; differs from purchase) |

**part_model**: a kind of consumable, not an instance (`16x25x1 MERV 11 filter`) = `product` + `tagged`

| Field | Type |
|---|---|
| category | string: filter, bulb, battery, belt, cartridge, … |
| spec | string (`16x25x1 MERV 11`, `A19 E26 2700K`) |
| typical_price | number |
| where_to_buy | ref organization (edge `sold_by`) |

`appliance -uses-> part_model {quantity: 1}` answers "what filter", and a
maintenance event's `refs.part` says which one went in.

Maintenance due dates: `maintenance_interval_days` plus the latest
`maintenance` event (or its `next_due`) gives "due in 30 days"; this becomes a
saved view (`maintenanceDue()`), not a stored field.

### 3.3 Next round (not designed yet)

utility points (water/gas shutoffs, panels), circuits and what they serve,
home projects/renovations, vehicles, then people.

## 4. Engine changes this needs

| # | Change | Why |
|---|---|---|
| E1 | `unique` on field specs, enforced per type | serials (1.5) |
| E2 | `history: true` on ref fields: replacing ends the old edge (valid_to) and dates the new one; `as_of` on upsert | installs, pool membership (1.2) |
| E3 | typed props on edge specs (`member_of {vdev, role}`) | pools |
| E4 | `suggestions` on string fields (UI datalists, librarian prompt) | open-ended categories |
| E5 | catalog `version` + recorded migrations (SDK scripts) | 1.7 |
| E6 | saved views (named SDK functions) shown in the UI and SDK | derived summaries, maintenance due |

## 5. Migration of what exists

1. Split `purchasable` → `product` + `acquired` + `warrantied` (field names kept, so props carry over; types re-point).
2. `component` trait → `installable` with a dated `installed_in` edge.
3. sierra / romeo: move `cpu`/`gpu`/`storage` strings into `cpu_*` fields, **gpu** nodes (RX 6650 XT; Arc B580, Arc A380), **drive** nodes with serials (read from the machines), **storage_pool** nodes (`trove`, `vault`) with `member_of` edges from `zpool status`.
4. The test-era `component` node for the RX 9070 XT does not exist on romeo (that was local test data); nothing to migrate.

## 6. Open questions (answered above, kept for the record)

1. sierra's bcachefs pool has a cold tier on a romeo zvol over NVMe/TCP. Model the zvol as a `volume` node (member_of sierra's pool, hosted_on romeo), or leave it as a note on the pool for now?
2. Should laptops/phones/tablets be `computer` (role laptop/phone) or their own `device` type?
3. SMART readings: record them by hand/agent occasionally, or add a smartctl exporter to romeo (none is configured today) and have almanac pull from Prometheus?
4. Home: one `home` place with rooms, or do you also want outdoor zones (yard, garden beds) and outbuildings now?
