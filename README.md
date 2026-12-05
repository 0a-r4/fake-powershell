<div align="center">
  <img src="./assets/icon.png" alt="Logo" width="120" height="120">
  <h1>Fake PowerShell - for roblox</h1>
  <p>A Roblox program made just for fun</p>
</div>

Run PowerShell commands right from Roblox Studio's Script Editor. It's literally made just for fun.

![demo](./assets/demo.gif)

## Prerequisites

* **OS:** Windows (required to run PowerShell)
* **Python:** Python 3.7 or higher (uses standard libraries only, no `pip install` needed)
* **Roblox Studio:** HTTP Requests must be enabled in your place settings

## Installation & Usage

1. **Install the Plugin**
   Move `powershell-plugin.rbxmx` into your Roblox Studio local plugins folder:
```text
   %localappdata%\Roblox\Plugins
```
   You can also open this folder directly in Roblox Studio via **Plugins > Plugins Folder**.
   
   Alternatively, drag and drop `powershell-plugin.rbxmx` into Roblox Studio, right-click the object in the Explorer, and select **Save / Export > Save as Local Plugin**.

2. **Start the Local Server**
   Open a terminal in the project directory and run:
```
python src/server.py
```

3. **Enable HTTP Requests**
   Open a place in Roblox Studio, go to **Home > Game Settings > Security**, and turn on **Allow HTTP Requests**.

4. **Run**
   Activate the plugin from the **Plugins** tab in Roblox Studio and start using PowerShell through the Script Editor.

## Disclaimer

This tool executes real PowerShell commands on your local machine. Use it strictly for personal fun on `127.0.0.1` (localhost). Do not expose the local server port to external networks, and avoid running untrusted scripts.