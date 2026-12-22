# dmgbuild settings for Mindora's disk image (scripts/make-dmg.sh passes the -D values).
# The icons sit on the spots the background (Apps/macOS/DMG/background.png, drawn by
# Gallery.diskImageBackground) leaves for them: Mindora at (180, 190), Applications at (480, 190),
# the Read Me at (330, 318).
import os.path

application = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
readme = defines["readme"]  # noqa: F821
appname = os.path.basename(application)

files = [application, readme]
symlinks = {"Applications": "/Applications"}
icon = defines.get("icon")  # noqa: F821
background = defines["background"]  # noqa: F821

format = "ULFO"  # LZFSE-compressed: smaller than zlib, opens on every macOS Mindora runs on.
filesystem = "HFS+"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
default_view = "icon-view"
window_rect = ((200, 140), (660, 400))
icon_size = 104
text_size = 13
arrange_by = None
icon_locations = {
    appname: (180, 190),
    "Applications": (480, 190),
    os.path.basename(readme): (330, 318),
}
