# fanind on coolermaster

[fanin](https://github.com/polandy/fanin)'s daemon runs on coolermaster as the system unit
`fanind.service`, declared in [`modules/system-manager/fanind.nix`](../../modules/system-manager/fanind.nix)
and turned on in `hosts/coolermaster/system.nix` (`fanind.enable`). It is modelled on fanin's
`deploy/systemd/fanind.service`, with the changes fanin's install doc names for Claude workers:

- runs as `andy`, not `fanin`, because Claude workers run in andy's herdr server; no `ProtectHome`;
- binary, config and env file stay where the pilot had them: `~/.local/share/fanin/bin/fanind`,
  `--config ~/.config/fanin`, `EnvironmentFile=~/.config/fanin/fanind.env`;
- `PATH` starts with `~/.nix-profile/bin`, where `git` and `gh` come from (`herdr`, `claude` are in `/usr/bin`);
- `Restart=on-failure`, after `network-online.target`, started by `system-manager.target` (wanted by
  `graphical.target`) on boot and on `just switch`;
- `X-RestartIfChanged=false`: `just switch` never restarts a running fanind, since that kills running tasks.

`NoNewPrivileges=true` is kept from the pilot unit. It blocks `sudo`, so before fanin gets an
opencode worker kind (fanind runs `sudo -n -u aiagent`), drop that line.

## Host-local files

Nix never reads them; they stay as the pilot set them up. Create them before the first `just switch`
(fanin's install doc): without `fanind.env` the unit fails to start and stays failed.

| File | What |
|---|---|
| `~/.local/share/fanin/bin/fanind` | the binary; replace it, then `sudo systemctl restart fanind` at a free point (below) |
| `~/.config/fanin/` | fanin config (`fanin.yaml`, `projects/`, ...) and the store |
| `~/.config/fanin/fanind.env` | owner and forge tokens (`FANIN_OWNER_TOKEN`, `GH_TOKEN`), mode 0600 |

`~/.local/share/fanin/run-fanind.sh` (the hand-run start) is no longer used; do not start it next
to the unit, it would fight the unit for the port.

## Cutover from the hand-made unit (once)

Before this module, fanind ran from a hand-written `/etc/systemd/system/fanind.service` (enabled in
`multi-user.target`). The Nix unit has the same name, so systemd never runs two of them. A
`just switch` alone would back the hand file up, link the Nix one and leave the running fanind as
it is (starting an active unit does nothing); the old `multi-user.target.wants` link would stay.
So switch over by hand, at a free point:

```bash
fanin status          # wait for merge=free and no running task
sudo systemctl disable --now fanind
sudo mv /etc/systemd/system/fanind.service ~/fanind.service.hand   # kept for a rollback
sudo systemctl daemon-reload
just switch           # links the Nix unit and starts it via system-manager.target
systemctl status fanind
journalctl -u fanind -n 20 --no-pager   # "fanind: serving" with the address
fanin doctor          # systemd row: ok (active)
```

If `just switch` fails, or fanind does not come up after it (`systemctl status fanind` not active,
no "fanind: serving" in the journal), roll back with
`sudo mv ~/fanind.service.hand /etc/systemd/system/fanind.service && sudo systemctl daemon-reload && sudo systemctl enable --now fanind`.

If the hand-run `run-fanind.sh` holds the port instead, stop that pid at `merge=free` and run
`just switch`.

Later changes to the unit are linked by `just switch` but take effect only on a restart; restart at
`merge=free`: `sudo systemctl restart fanind`.

## fanin doctor

`fanin doctor`'s `systemd` row runs `systemctl is-active fanind`. It only works because the unit
keeps that name; do not rename it. Between `disable --now` and `just switch` the row shows
`inactive`.

## Check the unit

```bash
bash modules/system-manager/tests/fanind-unit.sh "$(nix build --no-link --print-out-paths .#systemConfigs.coolermaster)"
```

It checks the built unit against the pilot's binary path, flags, user, env file and restart policy.

CI runs the same check after building `systemConfigs.coolermaster`, so a change that breaks it fails the
`system coolermaster` job.
