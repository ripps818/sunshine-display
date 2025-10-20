#!/bin/sh

set -e

# This script is intended to be used with Sunshine's 'do'/'undo' commands.
# 'on' should be in the 'do' command, and 'off' in the 'undo' command.
#
# It requires 'jq' to be installed for parsing JSON output from kscreen-doctor.

# --- Display Configuration ---
# Find your display names by running: kscreen-doctor -o
# Set the primary display that Sunshine will stream from.
PRIMARY_DISPLAY="DP-1"

# List all other displays that should be disabled during the stream, separated by spaces.
SECONDARY_DISPLAYS="DP-2 HDMI-A-1"

# Path to the Sunshine API credentials file.
# This file must contain your Sunshine API username and password.
# API_USER="your_user"
# API_PASS="your_pass"
# For security, set its permissions to 600: chmod 600 ~/.config/sunshine/api-creds.conf
SUNSHINE_CREDS_FILE="$HOME/.config/sunshine/api-creds.conf"
# --- End Configuration ---

# Use the user's runtime directory for temporary files. This is a tmpfs (in-memory).
if [ -z "$XDG_RUNTIME_DIR" ]; then
    XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi
CONFIG_FILE="$XDG_RUNTIME_DIR/sunshine_kscreen_restore.sh"

# Verify that the credentials file exists and has secure permissions.
if [ ! -f "$SUNSHINE_CREDS_FILE" ]; then
    echo "Error: Sunshine credentials file not found at '$SUNSHINE_CREDS_FILE'." >&2
    exit 1
fi
if [ "$(stat -c %a "$SUNSHINE_CREDS_FILE")" != "600" ]; then
    echo "Warning: Permissions for '$SUNSHINE_CREDS_FILE' are not 600. This could be a security risk." >&2
    echo "It is highly recommended to run 'chmod 600 \"$SUNSHINE_CREDS_FILE\"' to secure it." >&2
fi

# Function to check if a Sunshine stream is active via its API.
# Returns 0 (success) if a stream is active, 1 (failure) otherwise.
is_stream_active() {
    # Source credentials from the secured file.
    local API_USER API_PASS
    . "$SUNSHINE_CREDS_FILE"

    if [ -z "$API_USER" ] || [ -z "$API_PASS" ]; then
        echo "Error: API_USER or API_PASS not set in '$SUNSHINE_CREDS_FILE'." >&2
        return 1
    fi

    local is_active
    is_active=$(curl -s -k -u "${API_USER}:${API_PASS}" https://localhost:47990/api/status | jq '.clients | length > 0')

    if [ "$is_active" = "true" ]; then
        return 0 # Stream is active
    else
        return 1 # No stream
    fi
}

# Function to enable sunshine client settings
enable_sunshine_client() {
    # Check if a stream is already active using the status script.
    # This prevents us from changing the display config mid-stream.
    if is_stream_active; then
        echo "Sunshine stream is already active. Skipping display mode change."
        return 0
    fi
    
    if [ -z "$SUNSHINE_CLIENT_WIDTH" ] || [ -z "$SUNSHINE_CLIENT_HEIGHT" ] || [ -z "$SUNSHINE_CLIENT_FPS" ]; then
        echo "Error: Sunshine client environment variables are not set. Cannot determine display mode." >&2
        exit 1
    fi

    local hdr_mode
    if [ "$SUNSHINE_CLIENT_HDR" = "true" ]; then
        hdr_mode="enable"
    else
        hdr_mode="disable"
    fi

    # Save current configuration to a restore script
    echo "#!/bin/sh" > "$CONFIG_FILE"
    echo "# Generated on $(date)" >> "$CONFIG_FILE"
    kscreen-doctor --json | jq -r --arg fallback_mode "invalid-mode" '
        # Define a mapping for rotation values from number to keyword
        ({"1": "none", "2": "left", "4": "right", "8": "inverted"}) as $rotation_map |
    
        .outputs | map(select(.connected and .enabled)) | map(
            # Find the current mode object by matching currentModeId against the modes array
            ( . as $output | $output.modes[] | select(.id == $output.currentModeId) ) as $current_mode |
    
            # Construct the command string
            "kscreen-doctor " +
            "output." + .name + ".enable " +
            "output." + .name + ".mode." + ($current_mode.name // $current_mode.id // $fallback_mode) + " " +
            "output." + .name + ".position." + (.pos.x|tostring) + "," + (.pos.y|tostring) + " " +
            "output." + .name + ".scale." + (.scale|tostring) + " " +
            # Use the map to translate the rotation number to a keyword
            "output." + .name + ".rotation." + ($rotation_map[(.rotation|tostring)] // "none") + " " +
            (if .hdr == true then "output." + .name + ".hdr.enable " else "" end) +
            (if .wcg == true then "output." + .name + ".wcg.enable " else "" end)
        ) | .[]
    ' >> "$CONFIG_FILE"
    chmod +x "$CONFIG_FILE"

    # Construct the arguments to disable secondary displays
    local disable_args=""
    for display in $SECONDARY_DISPLAYS; do
        disable_args="$disable_args output.$display.disable"
    done

    loginctl unlock-session
    kscreen-doctor "output.${PRIMARY_DISPLAY}.mode.${SUNSHINE_CLIENT_WIDTH}x${SUNSHINE_CLIENT_HEIGHT}@${SUNSHINE_CLIENT_FPS}" "output.${PRIMARY_DISPLAY}.hdr.${hdr_mode}" "output.${PRIMARY_DISPLAY}.wcg.${hdr_mode}" ${disable_args}
    echo "Display setup commands sent. Waiting for changes to apply..."
    sleep 3 # Give the display server a few seconds to apply the new geometry.
}

# Function to restore original display settings
disable_sunshine_client() {
    # Wait until the stream has actually ended before reverting display changes.
    # This prevents a race condition where the 'undo' command runs before the client disconnects.
    echo "Stream ending. Waiting for client to disconnect before restoring displays..."
    while is_stream_active; do
        sleep 1
    done
    echo "Client disconnected."

    if [ -f "$CONFIG_FILE" ]; then
        echo "Restoring display configuration..."
        sh "$CONFIG_FILE"
        echo "Display restore commands sent. Waiting for changes to apply..."
        sleep 3 # Give the display server a few seconds to apply the new geometry.
        # Clean up the restore script
        rm "$CONFIG_FILE"
    else
        echo "Restore script not found: $CONFIG_FILE. Cannot restore display settings." >&2
    fi
    echo "Locking session."
    loginctl lock-session
}

# Check the flag and call the appropriate function
case "$1" in
    on) enable_sunshine_client ;;
    off) disable_sunshine_client ;;
    *) echo "Usage: $0 {on|off}" >&2; exit 1 ;;
esac
