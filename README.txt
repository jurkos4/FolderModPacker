Pack Mod

Double-click PackMod.bat.

1. Close the Brick Rigs ModKit if it is open.
2. Pick the mod folder (the one with the .uplugin).
3. The project box fills in when the mod is inside the ModKit. If it stays empty, pick the folder that contains BrickRigs.uproject.
4. Optional: pick the game's BrickRigs\Mods folder. The packed mod is copied there.
5. Press Pack. Leave "Cook first" checked.

The cook is the same ModKit cook the editor uses. It takes a while. Every other file in the mod, including .brv, .brm and .png, goes into that same pak. Uncooked .uasset and .umap files are left out, because the game cannot load them.

Windows and the Brick Rigs ModKit are required. Zip this folder to share the app. Do not put this folder inside the mod, or it will be packed too.
