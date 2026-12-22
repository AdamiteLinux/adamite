#!/usr/bin/env python3
"""Write a hybrid (BitTorrent v1 and v2) torrent for one file, with an HTTP web seed.

Usage: make-torrent.py FILE WEB_SEED_URL OUTPUT.torrent
"""
import os
import sys

import libtorrent as lt

path, url, output = sys.argv[1:]
files = lt.file_storage()
lt.add_files(files, path)
torrent = lt.create_torrent(files)  # hybrid unless told otherwise
# shortcut: the next ISO replaces the file at this URL, so an older torrent loses its web seed.
# Give each ISO its own name if old torrents must keep working.
torrent.add_url_seed(url)
lt.set_piece_hashes(torrent, os.path.dirname(os.path.abspath(path)))
data = lt.bencode(torrent.generate())

info = lt.torrent_info(lt.bdecode(data))
assert info.info_hashes().has_v1() and info.info_hashes().has_v2(), "not a hybrid torrent"
with open(output, "wb") as file:
    file.write(data)
