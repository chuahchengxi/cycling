# DataMall map layers

LTA's map layers (shapefiles in SVY21), pulled at build time into `datamall/` (gitignored).
The app never goes online for them; the builders in `scripts/map` and `scripts/places`
read them with `--datamall datamall/` and bake what they need into the bundled files.

    python3 -I scripts/datamall/pull.py        # all layers, from the public static-data page, no key
    python3 -I scripts/datamall/shp.py --real  # sanity check: LTA's MRT exits sit by LTA's bike parking

LTA refreshes them quarterly. If the static page changes its file names so a layer isn't
found, run with the key in your own terminal (never paste it anywhere):
`read -s LTA_ACCOUNT_KEY && export LTA_ACCOUNT_KEY && python3 -I scripts/datamall/pull.py`.

Checks, no data needed: `svy21.py --check`, `shp.py --check`, `pull.py --check`.

## Licence

Every DataMall dataset is under the Singapore Open Data Licence v1.0 (DataMall home page:
"Use of LTA's datasets and APIs on DataMall constitutes acceptance of the Singapore Open
Data Licence"). Checked 2026-12-03. The app must show, for each dataset used:

> Contains information from {dataset} accessed on {date} from LTA DataMall which is made
> available under the terms of the Singapore Open Data Licence version 1.0
> https://datamall.lta.gov.sg/content/datamall/en/SingaporeOpenDataLicence.html

The link is required. The date is each layer's `datamall/<Layer>/fetched.txt`.
