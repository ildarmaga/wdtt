# WDTT Panel

Install the latest compatible panel release on a Debian or Ubuntu Linux amd64 host. Run as root:

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/ildarmaga/wdtt/main/install.sh)
```

The installer uses `ildarmaga/wdtt` and selects only non-prerelease `panel-v*` releases containing the Linux amd64 archive and checksum plus `update.sh` and its checksum. The legacy `v1.5.76` release remains available and is not treated as a panel release. To install a specific panel version, pass its tag (for example `panel-v1.0.0`) to the installer. Fork repositories are not supported by the panel updater.