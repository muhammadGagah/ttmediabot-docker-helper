# TTMediaBot Docker Helper

This repository provides `tthelper.sh`, a command-line helper script designed to run **TTMediaBot** inside Docker without requiring users to build Docker images manually.
The script automatically pulls the prebuilt TTMediaBot image from Docker Hub, creates isolated bot instances, and manages containers in a clean and convenient way.

---

## What is TTMediaBot?

TTMediaBot is an audio playback bot developed for **TeamTalk**, a VoIP and conferencing system commonly used for voice chat, streaming, and accessible communication.

Key features of TTMediaBot include:
*   Playing audio from YouTube, local files, streaming URLs, and other services.
*   Controlling playback using TeamTalk chat commands.
*   Supporting playlists, seeking, volume control, and fading.
*   Extensible Python-based architecture.

TTMediaBot is created and maintained by **gumerov-amir**, and the original repository can be found here:
[https://github.com/gumerov-amir/TTMediaBot](https://github.com/gumerov-amir/TTMediaBot)

The script in this repository does not modify the original TTMediaBot project, it simply provides an automated and user-friendly Docker-based runtime environment.

---

## Features

*   **No manual image build required**: Automatically pulls the prebuilt image.
*   **Automatic Container Recreation**: `pull` replaces existing managed containers with the newly downloaded images while preserving their running or stopped state.
*   **Easy Setup**: Installs Docker (Debian/Ubuntu) if missing.
*   **Multi-Bot Support**: Run multiple bots with separate configurations and cookies.
*   **Resource Control**: Limit CPU and Memory usage per bot.
*   **Optional YouTube PO Tokens**: Disabled by default for Premium-cookie setups, with explicit per-bot opt-in and one shared bgutil provider.
*   **Cleaner Audio Logs**: Runs the container with the same quiet audio startup strategy used in the maintained local helper.
*   **Simple Commands**: Intuitive commands to create, run, and manage bots.

---

## Installation

1.  **Clone the repository**:
    ```bash
    git clone https://github.com/MuhammadGagah/ttmediabot-docker-helper.git
    cd ttmediabot-docker-helper
    ```

2.  **Make the script executable**:
    ```bash
    chmod +x tthelper.sh
    ```

---

## User Guide

### 1. Create a New Bot
Use the `new` command to create a config folder.

```bash
sudo ./tthelper.sh new
```
*   You will be asked for bot details (nickname, server, ports, etc.).
*   Paste your cookies when prompted.
*   **Safe Creation**: The folder and config files are only created *after* you finish entering all information.

### 2. Run a Bot
Use the `run` command to start a bot using an **existing configuration folder**.

```bash
sudo ./tthelper.sh run <folder_name>
```
*   **Example**: `sudo ./tthelper.sh run my_bot`
*   **Function**:
    *   Finds the folder (e.g., `my_bot`) in the current directory.
    *   Creates and starts a Docker container with the same name.
    *   Mounts the folder so the bot uses your `config.json` and `cookies.txt`.
    *   Applies the helper's managed runtime command so PulseAudio and mpv audio backend logs stay quiet in normal operation.
    *   Starts one shared PO Token Provider when enabled and passes its local URL to the bot.

### 3. Configure the YouTube PO Token Provider

The provider is **disabled by default**, so YouTube Premium users do not need to change anything. A bot without an explicit provider setting is created with `YTDLP_NO_PLUGINS=1`, preventing the installed bgutil plugin from loading.

For a non-Premium bot that needs PO tokens, download the provider image before stopping or recreating an existing bot. This keeps the bot running while the first, potentially slow download completes:

```bash
sudo docker pull brainicism/bgutil-ytdlp-pot-provider:1.3.1-deno
sudo ./tthelper.sh pot <folder_name> on
sudo ./tthelper.sh stop <folder_name>
sudo ./tthelper.sh run <folder_name>
```

Wait until `docker pull` finishes before running `stop`. The first compressed download is approximately 102 MiB on amd64 or 114 MiB on arm64. Other bots with the provider enabled reuse the same local image and shared provider container.

To cancel a provider image pull that is running in the foreground, press `Ctrl+C`. Docker keeps layers that have already finished downloading, while an unfinished layer might be downloaded again when you retry. Run the same standalone `docker pull` command again and wait for it to finish. If you already ran `pot <folder_name> on` and stopped the bot, the setting remains enabled, so you only need to start it again afterward:

```bash
sudo docker pull brainicism/bgutil-ytdlp-pot-provider:1.3.1-deno
sudo ./tthelper.sh run <folder_name>
```

The `on` setting is stored as `.pot-provider-enabled` inside that bot's data folder and remains effective after future recreations. All enabled bots share one provider container bound to `127.0.0.1:4416`; cookies and bot data remain separate per bot.

Disable it again or check the effective setting:

```bash
sudo ./tthelper.sh pot <folder_name> off
sudo ./tthelper.sh pot <folder_name> status
```

If the bot container already exists, apply a changed `on/off` setting by recreating it with `stop` followed by `run`.

For a one-time override without saving a per-bot marker, place `TTMB_POT_ENABLED` before the helper command.

An explicit environment value takes priority over per-bot markers during that one helper invocation:

*   `TTMB_POT_ENABLED=1`: enables the provider for bots affected by that command.
*   `TTMB_POT_ENABLED=0`: disables the provider for bots affected by that command.

The affected bots depend on the complete helper command:

*   Enable the provider only for the newly created `music` container:
    ```bash
    sudo TTMB_POT_ENABLED=1 ./tthelper.sh run music
    ```

*   Force-enable the provider for every bot recreated by an update:
    ```bash
    sudo TTMB_POT_ENABLED=1 ./tthelper.sh update --all
    ```
    This override also applies to Premium bots and bots with a saved `pot off` setting for that recreation. For a normal update that respects each bot's `pot on/off` marker and the default-off behavior, use:
    ```bash
    sudo ./tthelper.sh update --all
    ```

*   Force-enable the provider for every bot recreated after pulling images, and update/recreate the shared provider:
    ```bash
    sudo TTMB_POT_ENABLED=1 ./tthelper.sh pull
    ```
    For a normal pull that respects each bot's saved setting, use `sudo ./tthelper.sh pull`.

The environment override is not saved to the bot folder. The resulting container retains its environment across ordinary Docker restarts, but removing and recreating it later without the override returns to its saved per-bot setting or the default off state. The shared provider is not automatically stopped when one bot is disabled because another enabled bot may still be using it.

Provider diagnostics:

```bash
sudo ./tthelper.sh pot-status
sudo ./tthelper.sh pot-logs
```

### 4. Manage Bots
*   **Stop a bot**:
    ```bash
    sudo ./tthelper.sh stop <container_name>
    ```
    Stops and removes the container. Your config and data folder remain safe.

*   **View logs**:
    ```bash
    sudo ./tthelper.sh logs <container_name>
    ```
    Press `Ctrl+C` to exit.

*   **List all bot folders**:
    ```bash
    sudo ./tthelper.sh ls
    ```

*   **List running containers**:
    ```bash
    sudo ./tthelper.sh ps
    ```

### 5. Manage Cookies
Update `cookies.txt` easily without manually editing files.

*   **Update one bot**:
    ```bash
    sudo ./tthelper.sh cks <folder_name>
    ```
    Paste new cookies and press `Ctrl+D`.

*   **Update ALL bots**:
    ```bash
    sudo ./tthelper.sh cks-all
    ```
    Updates cookies for **every** bot folder associated with the image.

### 6. Updates & Maintenance
*   **Update Bot Dependencies for all bots**:
    ```bash
    sudo ./tthelper.sh update --all
    ```
    Creates one temporary builder container, updates `pip` dependencies once, commits the result into a new local TTMediaBot image, removes the builder, and recreates every managed bot container from that image. Running and stopped states are preserved.

    Calling `update` without an argument remains an alias for `update --all`:

    ```bash
    sudo ./tthelper.sh update
    ```

*   **Update the image and recreate one bot only**:
    ```bash
    sudo ./tthelper.sh update <container_name>
    ```
    Builds the updated shared image in the same way, but recreates only the selected bot. Other bots continue using their current image until they are recreated or `update --all` is run.

    Successful updates remove the temporary builder and container rollback backups. The previous image is also removed as soon as no container references it. For a single-bot update, the previous image is retained if other containers still use it; this is active data rather than an unused backup.

*   **Limit Resources** (CPU/RAM):
    ```bash
    sudo ./tthelper.sh limit <folder_name>
    ```
    Sets limits (e.g., `0.5` CPU, `512m` RAM). Applied automatically on the next `run`.

*   **Update Docker Image**:
    ```bash
    sudo ./tthelper.sh pull
    ```
    Downloads the latest TTMediaBot image. The configured PO Token Provider image is also pulled and recreated when at least one affected bot has a persistent `pot on` setting or the command uses `TTMB_POT_ENABLED=1`. It then force-recreates all matching bot containers so they actually use the new image.

    Before pulling, the helper records which containers are running. Each old container is temporarily renamed as a rollback backup, the replacement is created from the new image, and the backup is removed only after successful creation. Running containers are started again; stopped containers remain stopped. Bot configuration, cookies, cache, and logs remain in their bind-mounted bot folders.

    After successful recreation, superseded TTMediaBot and provider image IDs are removed when no container references them. If a bot folder is missing or recreation fails, the helper leaves or restores the previous container and retains any image still needed for rollback instead of silently discarding it.

---

## Contributing
Contributions are welcome! Please open an issue or pull request on [GitHub](https://github.com/MuhammadGagah/ttmediabot-docker-helper).

## License
This project is licensed under the MIT License.
