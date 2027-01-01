# Bloomery admission

Hercules and Pegasus share a socket-activated system service. Systemd owns
the listener and passes it to the daemon on first use. Tmpfiles creates the
parent directory independently of the service, so Hercules runner mounts
survive restarts. The host check compares the daemon command against a TOML
file generated from each machine's expected limits.

The system profile provides the wrapped client. PAM supplies the socket
default at login, so terminals, graphical applications and direnv inherit it.
Project shells can put their own client first on PATH.
