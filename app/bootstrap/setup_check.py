"""bootstrap.setup_check - This module provides functions to check the
environment setup for the Maintenance Assistant. It checks if the required
commands are installed, if the virtual environment is activated, and initializes
a tmux session. It also includes a function to run updates for the application.
"""

import subprocess
import os
import sys

import libtmux
from libtmux.constants import PaneDirection

from app.configs.constants import ROOT_DIR, SESSION_NAME
from app.utils.command_runner import CommandRunner

cmd = CommandRunner()


def run_updates() -> None:
    """Run application updates."""

    print("Checking for updates...")
    try:
        if not cmd.run(
            ["bash", f"{ROOT_DIR}/upgrade.legacy.sh", *sys.argv[1:]]
        ):
            print("Updates applied successfully.")

            # Restart the script after updates
            os.execv(sys.executable, ["python3"] + sys.argv)
            sys.exit(0)

        print(
            "No updates found or update failed. "
            "See the output above for details."
        )
    except subprocess.CalledProcessError as e:
        print(f"Error during update: {e}")
        sys.exit(1)


def tmux_activated() -> bool:
    """Check if the script is running inside a tmux session.

    Returns:
        bool: True if running inside tmux, False otherwise.
    """
    return "TMUX" in os.environ


def venv_activated() -> bool:
    """Check if the script is running inside a virtual environment.

    Returns:
        bool: True if running inside a virtual environment, False otherwise.
    """
    return hasattr(sys, "real_prefix") or (
        hasattr(sys, "base_prefix") and sys.base_prefix != sys.prefix
    )


def init_tmux() -> None:
    """Initialize a tmux session with a specific layout."""
    server = libtmux.Server()
    existing_session = server.sessions.get(
        session_name=SESSION_NAME, default=None
    )

    if existing_session:
        try:
            existing_session.attach()
        except Exception:
            print(
                "Session closed, feel free to reattach later using"
                f"`tmux attach -t {SESSION_NAME}`"
            )
            sys.exit(0)
    else:
        # Create a new session
        session = server.new_session(session_name=SESSION_NAME)
        session.set_option("mouse", "on")

        # Create a new window
        window = session.active_window

        # Split the window into panes
        right_pane = window.split(direction=PaneDirection.Right)
        right_pane.split(direction=PaneDirection.Below)  # right_top_pane

        # Send commands to the panes

        # execute assistant and pass through the current scripts arguments
        window.panes[0].send_keys(
            f'clear && {ROOT_DIR}/main.sh --skip-updates-check --skip-dep-check {" ".join(sys.argv[1:])} '
            "run legacy assistant"
        )

        # execute worker and pass through the current scripts arguments
        window.panes[1].send_keys(
            f'clear && {ROOT_DIR}/main.sh --skip-updates-check --skip-dep-check {" ".join(sys.argv[1:])} '
            "run worker && exit"
        )

        # open clean shell pane
        window.panes[2].send_keys(
            "clear && sleep 1 && "
            'echo ">_ Use this terminal for manual commands:"'
        )

        # focus on the first pane
        window.panes[0].select()

        try:
            session.attach()
        except Exception:
            print(
                "Session closed or detached.\n"
                "if it is detached feel free to reattach later using"
                f"`tmux attach -t {SESSION_NAME}`"
            )
            sys.exit(0)
