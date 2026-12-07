# When every secret in this repo must be rotated: "YYYY-MM-DD", "never", or "unknown".
#
# Every secret needs an entry (a host build fails otherwise), so a new secret is never silently
# untracked. Desktop hosts list due, expired and "unknown" entries at the start of every shell.
# `just edit-secret <name>` asks for the date after editing; `just set-secret-expiry <name>`
# changes it alone. One entry per line, sorted: the recipes rewrite this block.
{
  clan_nixos_anywhere_key = "never";
  github_runner_actionable_work = "2027-12-04";
  github_runner_tghanken = "2027-12-03";
  matrix_registration_token = "never";
  niks3_upload_token = "never";
  nix_gh_read_pat = "2027-12-03";
  nix_store_signing_key = "never";
  openrig_gh_token = "2027-12-05";
  restic_password = "never";
  restic_r2_env = "2027-12-03";
  syncthing_key = "never";
  tailscale_key = "2027-03-03";
  tghanken_ssh_key = "never";
}
