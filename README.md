# crisium

crisium is a validator for applications that settle disputes with Cartesi's permissionless refereed tournaments (PRT)
on Dave. It computes the honest claim of each epoch with the Cartesi Machine emulator and defends it in the tournament.
Run as a sentinel, it computes the same claims without signing anything and reports when the honest claim is at risk.

crisium was developed in cartesi/machine-emulator, under `doc/recipes`, and its history was extracted from there. Its
layout, build and CI are being set up (cartesi/machine-emulator#457).

## License

crisium is licensed under the LGPL 3.0. See [COPYING](COPYING).
