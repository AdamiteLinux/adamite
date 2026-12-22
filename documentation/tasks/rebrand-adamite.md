# Rebrand Adamite

Since 2b83c9e (2026-12-15) the image is built `FROM` Fedora's `fedora-bootc`, not Anatase, so it inherits no Anatase layers or artwork. The logos, Plymouth watermark, Plasma splash and Fastfetch art in `files/branding/` are Adamite's own bipyramid (58550e4). Some keep Anatase's file names so they replace Anatase's files in the KDE examples. Git history holds no Anatase artwork.

## Remaining

- [ ] Delete the GHCR versions of `adamite` pushed from 2026-10-10 to 2026-12-15. They were built on Anatase and carry its artwork in their base layers.
- [ ] The `examples/` Containerfiles still start `FROM` Anatase. CI doesn't publish them; anyone who builds and publishes one redistributes Anatase's artwork.
