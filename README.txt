Folder packing helper
No bullshit mod packer for BRMK.
Compared to UE4 packing, this packs EVERY SINGLE FILE inside your mod folder, so assets aren’t ignored such as .brv files
Auto installs the mod into your live game.

Double-click PackMod.bat.

1. Close the Brick Rigs ModKit if it is open.
2. The ModKit list fills in by itself. If more than one version is installed, pick the one you want.
3. Pick the mod. Mods in that ModKit are listed. Browse if yours is somewhere else.
4. The game Mods folder fills in when Brick Rigs is installed through Steam. Clear it to skip copying into the game.
5. Press Pack. Leave "Cook first" checked.

The cook is the same ModKit cook the editor uses. It takes a while. Every other file in the mod, including .brv, .brm and .png, goes into that same pak. Uncooked .uasset and .umap files are left out, because the game cannot load them.

Windows and the Brick Rigs ModKit are required.
