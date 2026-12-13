# EcoNet Matter

A Matter bridge for Rheem EcoNet water heaters. Every water heater on an EcoNet account appears in Apple Home, Google Home or another Matter controller as a thermostat, with the native Matter water heater and an electrical sensor alongside it. It's a [matter-manager](https://github.com/Crystal-Matter/matter-manager) bridge, and it also runs on its own with Docker Compose.

It uses the [EcoNet shard](https://github.com/stakach/econet.cr) and the [Crystal Matter](https://github.com/Crystal-Matter/matter/tree/develop) library. EcoNet heaters have no local API, so the bridge talks to them through the EcoNet cloud service, the same one the EcoNet app uses.

## What each heater looks like

Each heater is one bridged device under the bridge's aggregator, made of three endpoints:

| Endpoint | Matter device type | Controls and readings |
| --- | --- | --- |
| The device's own | Thermostat `0x0301` | The one Apple Home shows: target temperature, Off and Heat, and whether it's heating |
| A part | Water Heater `0x050F` | Water Heater Management, Water Heater Mode and a heating-only Thermostat, for controllers that support water heaters |
| A part | Electrical Sensor `0x0510` | Electrical power and energy, with Power Topology linking them to the heater |

- **Both thermostats operate the same heater.** **Off** selects EcoNet's Vacation mode, which some models call **Holiday**. **Heat** restores the heating mode the heater had before. A heater must offer Vacation or Holiday and at least one heating mode to be bridged.
- **Temperatures** use the heater's own set point limits and are sent in Celsius. EcoNet reports the target but not the water temperature, so the Apple Home thermostat shows the target as its current temperature.
- **Water Heater Management** reports heat demand and, when the heater reports it, how much hot water is left in the tank.
- **Timed Boost** works on heaters with a High Demand or Performance mode. When the boost ends or is cancelled, the heater goes back to its previous mode, and the same happens if the bridge stops or restarts during a boost. Some Rheem models, including Nash, have a separate Boost control. The bridge doesn't map that one, because its EcoNet command hasn't been verified.

Changes made in the EcoNet app show up in the home app within a few seconds.

## Install with matter-manager

1. Add the bridge with `Crystal-Matter/econet-matter`.
2. In its settings, enter your EcoNet email and password, and your time zone, such as `Australia/Sydney`.
3. Start it. The manager pairs with the bridge, and **Pairing** gives you the code for your home app.

Every water heater on the account is bridged. To bridge only some, list their serial numbers under `ECONET_SERIAL_NUMBERS`. The bridge's log lists the account's heaters if a serial number doesn't match.

## Run it with Docker Compose

Use a Linux machine on the same LAN as your Matter controller. Compose uses the host network and keeps the bridge's state in `./matter-data/`, mounted at `/data`.

Create a `.env` file beside `docker-compose.yml`:

```dotenv
ECONET_EMAIL=you@example.com
ECONET_PASSWORD='your EcoNet password'
TZ=Australia/Sydney
```

The container runs as UID and GID 1000. To use another account, set `MATTER_UID` and `MATTER_GID` in `.env` to its `id -u` and `id -g`. That user must be able to write to `matter-data/`:

```sh
sudo chown -R 1000:1000 ./matter-data/
docker compose pull
docker compose up -d
docker compose logs -f econet-matter
```

Pair with the manual pairing code from the log. Keep `matter-data/` private: it holds the bridge's Matter keys.

To build the image yourself, uncomment `build: .` in `docker-compose.yml` and run `docker compose up -d --build`.

### Settings

| Environment variable | Purpose |
| --- | --- |
| `ECONET_EMAIL` | The EcoNet account's email address. Required |
| `ECONET_PASSWORD` | The EcoNet account's password. Required |
| `ECONET_SERIAL_NUMBERS` | Bridge only these heaters, serial numbers separated by commas. By default every water heater on the account is bridged |
| `TZ` | The heaters' time zone, such as `Australia/Sydney`. EcoNet reports energy use by day in this zone |
| `ECONET_POWER_FILE` | A file holding a heater's current power in watts, from a separate meter. Only used when the bridge has one heater |
| `MATTER_STORAGE_FILE` | The bridge's pairing, saved modes and energy totals. Defaults to `data/econet-matter.yml`, and `/data/econet-matter.yml` in the image |
| `MATTER_PORT` | The Matter UDP port, 5540 by default. Each bridge on a host needs its own |
| `LOG_LEVEL` | `info` by default. `debug` and `trace` show more. MQTT packet dumps are always left out, because they can hold sign-in details |

If EcoNet can't be reached at startup, the bridge retries, waiting from 5 seconds up to 5 minutes between attempts, and at least a minute after EcoNet says there are too many requests. If EcoNet rejects the email and password, or a serial number doesn't match, the bridge waits until the settings are corrected and it's restarted, so it doesn't keep signing in with the wrong details.

While the bridge runs, it reads every heater from EcoNet each minute, and receives changes as they happen over EcoNet's MQTT connection. When EcoNet hasn't answered three times in a row, the heaters are shown as not responding until it answers again.

## Upgrading from 0.1

Version 0.1 exposed one heater as its own Matter device. From 0.2 it's a bridge, so controllers see a different device:

1. Remove the water heater from your home app.
2. Stop the old container, and move the old `matter-data/` aside.
3. Start 0.2 with an empty `matter-data/`, or install it with matter-manager, and pair it again.

The energy total starts again from zero.

## Electrical readings

- **Energy:** the bridge converts EcoNet's completed hourly kWh readings to Matter mWh. It reports the latest completed hour and a running total of the electricity imported since the bridge started recording. The total and the last hour it counted are saved, so a restart doesn't count anything twice. Each poll reads today's report, and yesterday's until that day is complete.
- **Power:** EcoNet doesn't report live power. With a meter, have it write a single number in watts, such as `450.5`, to the file named by `ECONET_POWER_FILE`. The reading is empty when the file is missing, isn't a number, or is more than two minutes old. With matter-manager, the meter can write into the bridge's `matter-data/` folder, which the bridge sees as `/data`, for example `ECONET_POWER_FILE=/data/power`.

Whether a home app shows energy readings depends on its support for the Electrical Sensor device type.

## Development

```sh
shards install
crystal spec
bin/ameba
```

The specs run the bridge against simulated heaters. They check:
- the endpoint layout
- that writes are queued and changes EcoNet rejects are rolled back
- that EcoNet reports don't overwrite a change on its way
- reachability
- stable endpoints when heaters are added, removed or reordered
- boost
- energy totals across restarts
- that a controller gets an answer while a slow command is on its way to EcoNet

To pair a controller such as `chip-tool` with simulated heaters, run the fixture with a fresh state file and use the pairing code it prints:

```sh
mkdir -p data
crystal run spec/support/serve_fixture.cr -- data/matter-fixture.yml
```

To run against your account from the checkout:

```sh
shards build econet-matter
export ECONET_EMAIL=you@example.com
read -rsp 'EcoNet password: ' ECONET_PASSWORD
export ECONET_PASSWORD
bin/econet-matter
```

### Publishing the image

Each release bumps the version in `shard.yml`. Controllers read it as the bridge's software version. Then, signed in to Docker Hub with access to `stakach/econet-matter`:

```sh
./scripts/publish-image.sh
```

It publishes `stakach/econet-matter:latest` for `linux/amd64` and `linux/arm64`.
