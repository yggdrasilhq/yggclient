# yggclient

A sync engine should not care about your phone's battery temperature. It should not know that
Tailscale is off, that you are on mobile data, or that the last `pkg upgrade` quietly broke sshd.
Somebody has to, though, on every laptop and every phone, and without a home for that glue each
device grows its own pile of hand-written wrappers.

yggclient is that home. [yggsync](https://github.com/yggdrasilhq/yggsync) stays a portable engine;
yggclient fetches it, renders each device's `~/.config/ygg_sync.toml`, installs the services,
timers, Termux widgets and schedulers, and decides at run time whether this is a good moment to
sync at all:

```mermaid
flowchart TD
    A[Termux job or shortcut] --> B{Battery ok}
    B -->|no| X[Defer run]
    B -->|yes| C{Temperature ok}
    C -->|no| X
    C -->|yes| D{Wi-Fi required and connected}
    D -->|no| X
    D -->|yes| E{NAS reachable}
    E -->|yes| F[Run yggsync]
    E -->|no| G{Tailscale enabled and route up}
    G -->|no| X
    G -->|yes| F
```

The wrappers check again mid-run and stop if conditions turn bad.

## The kind of thing it handles

On Android, `sv-enable sshd` works by deleting `$PREFIX/var/service/sshd/down`. That file ships
with the openssh package and is not a dpkg conffile, so every `pkg upgrade` puts it back, and from
then on the phone boots with sshd supervised but down. Nobody can log in until someone opens Termux
by hand. yggclient installs one enforcement routine, `~/.local/bin/ygg-sshd-ensure`, and drives it
from three independent triggers (the Termux:Boot hook, an apt post-invoke hook and a persisted
`termux-job-scheduler` watchdog), logging every decision to
`~/.local/state/ygg_client/sshd-ensure.log`.

## Start using it

On a laptop:

```bash
git clone https://github.com/yggdrasilhq/yggclient.git && cd yggclient
cp config/profiles.example.env config/profiles.local.env   # your values
bash scripts/yggsync/fetch-yggsync.sh
bash scripts/yggsync/render-config.sh desktop
export SAMBA_PASSWORD='your-password'
~/.local/bin/yggsync -config ~/.config/ygg_sync.toml -jobs screenshots-desktop -dry-run
bash scripts/install/install-service.sh                     # only once the dry-run looks sane
```

On Android, install Termux, Termux:API and Termux:Boot, then follow
[the Android first run](docs/operator-manual.md#android-from-fresh-termux). Two settings need
hands on the handset and no script can do them: battery set to **Unrestricted** for all three
Termux apps, and an **always-on** VPN for a phone that must be reachable off the LAN.

## Where to go next

- [docs/operator-manual.md](docs/operator-manual.md): config layers, every field you edit, the
  Android SSH setup, runtime overrides, the mounted-NAS variant, Obsidian guidance and
  troubleshooting.
- [yggsync](https://github.com/yggdrasilhq/yggsync): the engine and its TOML schema.

## License

GPL-3.0-or-later; documentation is CC BY-SA 4.0. Names and logos are covered by `TRADEMARKS.md`;
read `CONTRIBUTING.md` before sending a change.
