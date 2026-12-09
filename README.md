# ClusterVNC

Native macOS VNC viewer built with SwiftUI and AppKit, with a two-pane file manager for TightVNC servers.

[Русская версия](README.ru.md) · [Download the latest release](https://github.com/clustev/clustervnc/releases/latest)

## Features

- Multiple independent remote desktop sessions, with automatic reconnection after an interrupted connection. Outside file transfers, the client waits 10 seconds without server data before reconnecting.
- Fit and fixed zoom levels, display selection when supported by the server, configurable color depth and compression.
- Keyboard and mouse control, view-only mode, clipboard sharing and common remote keyboard shortcuts.
- Two-pane local and remote file browser with multi-selection, drag and drop, file and folder transfers, progress and cancellation. A status indicator shows when transfers are active, completed or failed. The server must support the TightVNC file-transfer extension.
- Address book with passwords stored in macOS Keychain, TCP port availability checks, and password-protected KeePass KDBX import and export.
- Optional SSH tunneling using the system SSH client, and optional VeNCrypt X.509 TLS.

## Download and installation

1. Download `ClusterVNC-AppleSilicon.zip` from [Releases](https://github.com/clustev/clustervnc/releases/latest).
2. Unzip the archive and move `ClusterVNC.app` to Applications.
3. Open the app. The current build is ad-hoc signed and **not notarized**; macOS may require you to approve it in Privacy & Security.

The current release requires **macOS 15 or later** and **Apple Silicon**. An Intel build is not included.

## Connect

Enter a hostname or IP address, port and, if required, VNC password. The default port is 5900. Use the flag button to save a connection; passwords are stored separately in Keychain. In the address book, the lightning button checks direct TCP reachability to the saved host and port; it does not verify VNC authentication and does not use an SSH tunnel.

To transfer files, connect to a compatible TightVNC server and open **File Transfer**. The left pane is remote and the right pane is local. Transfers stage partial files and support cancellation; resuming without server-side MD5 verification cannot guarantee that existing partial contents match.

## Security and compatibility

- **Require TLS is off by default.** Depending on the server and selected options, a VNC connection may be unencrypted. Use a trusted network, SSH tunnel, or Require TLS with a compatible server and trusted certificate. Requiring VeNCrypt can prevent TightVNC file-transfer capability discovery.
- SSH tunnels use existing keys or an SSH agent and strict host-key checking; interactive SSH password authentication is not supported.
- KDBX import supports password-protected KDBX 3.1/4.x databases with ClusterVNC entries or `vnc://` URLs; key-file authentication is not supported. Exported databases require a password.
- Display discovery, authentication modes and file transfer depend on server capabilities. Live interoperability and reconnection during transfers have not been comprehensively tested against every server. A previously identified risk remains around in-flight file operations when a connection drops and reconnects.
- The current release is Apple Silicon only. Intel Macs are not supported by the distributed binary.

## Build from source

Install Xcode or the Xcode Command Line Tools with Swift 6, and use macOS 15 or later. Swift Package Manager downloads the pinned KDBXKit dependencies during the first build.

```sh
git clone https://github.com/clustev/clustervnc.git
cd clustervnc
./build-app.sh
```

The script builds for `arm64` and places an ad-hoc-signed `ClusterVNC.app` and `ClusterVNC-AppleSilicon.zip` in `dist/`. The resulting app is not notarized. The vendored RFB library lives in `Vendor/swift-rfb`.

## License

ClusterVNC is distributed under the [MIT License](LICENSE). Third-party components have their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and the bundled license files.
