[![StepSecurity Maintained Action](https://raw.githubusercontent.com/step-security/maintained-actions-assets/main/assets/maintained-action-banner.png)](https://docs.stepsecurity.io/actions/stepsecurity-maintained-actions)

# setup-lxd

GitHub Action to install and configure [LXD](https://canonical.com/lxd) on a Linux runner, so that `lxc` can be used directly by the job without `sudo`.

## Usage

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: step-security/setup-lxd@v1

      - name: Launch a container
        run: |
          lxc launch ubuntu-minimal: my-container
          lxc exec my-container -- cat /etc/os-release
```

### Pick a channel

```yaml
- uses: step-security/setup-lxd@v1
  with:
    channel: 5.21/stable
```

### Custom initialisation

```yaml
- uses: step-security/setup-lxd@v1
  with:
    preseed: |
      networks:
        - name: lxdbr0
          type: bridge
          config:
            ipv4.address: auto
            ipv6.address: auto
      storage_pools:
        - name: default
          driver: zfs
          config:
            size: 5GiB
      profiles:
        - name: default
          devices:
            eth0:
              name: eth0
              network: lxdbr0
              type: nic
            root:
              path: /
              pool: default
              type: disk
```

## Inputs

| Name      | Default            | Description |
|-----------|--------------------|-------------|
| `channel` | `latest/candidate` | Snap channel to install LXD from. |
| `group`   | `adm`              | Group whose members can use the LXD socket. The default runner user is already in `adm`. |
| `preseed` | `''`               | LXD preseed YAML. When empty, LXD is initialised with default settings (`dir` storage pool, `lxdbr0` bridge). |
| `bridges` | `lxdbr0`           | Comma-separated LXD bridges to allow through Docker's firewall, so instances keep network access. |

## Outputs

None.
