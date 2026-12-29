{
  pkgs,
  closed,
  unit,
}:
# Exercise systemd's restart propagation with the exact installed unit.
# The guest stand-in only installs the original policy and stays alive.
pkgs.testers.runNixOSTest {
  name = "lab-browser-lifecycle";
  passthru.bloomery = ["STOCKHOUSE-CLIENT-HOSTS-005"];
  nodes.machine = {pkgs, ...}: {
    virtualisation.vlans = [];
    environment.systemPackages = [pkgs.nftables];
    users.users.tghanken = {
      isNormalUser = true;
      uid = 1000;
    };
    systemd.services.lab = {
      description = "Simulated lab guest";
      serviceConfig = {
        ExecStartPre = "${pkgs.nftables}/bin/nft -f ${closed}";
        ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };
    };
  };
  testScript = ''
    from datetime import timedelta

    machine.start()
    machine.wait_for_unit("multi-user.target")
    manual = "lab-private-browser.service"
    machine.succeed(f"ln -s ${unit}/{manual} /run/systemd/system/{manual}", "systemctl daemon-reload")
    machine.fail(f"systemctl start {manual}", "systemctl is-active lab")
    machine.succeed("systemctl start lab")
    table = "nft list table inet vm_lab"
    before = machine.succeed(table)
    assert "443" not in before
    pid = "systemctl show --value -p MainPID lab"
    original = machine.succeed(pid)
    for action in [f"stop {manual}", "restart lab", "stop lab"]:
        machine.succeed(f"systemctl start {manual}")
        assert "443" in machine.succeed(table)
        machine.succeed(f"systemctl {action}")
        machine.fail(f"systemctl is-active {manual}")
        assert machine.succeed(table) == before
        if action == f"stop {manual}":
            assert machine.succeed(pid) == original

    # A poweroff in the VM can make QEMU exit without a host stop job.
    machine.succeed("systemctl start lab", f"systemctl start {manual}")
    assert "443" in machine.succeed(table)
    machine.succeed("systemctl kill --kill-whom=main --signal=TERM lab")
    for name in ["lab.service", manual]:
        machine.wait_until_succeeds(
            f'test "$(systemctl show --value -p ActiveState {name})" = inactive',
            timeout=timedelta(seconds=10),
        )
    assert machine.succeed(table) == before
  '';
}
