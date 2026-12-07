# Modelling and Sizing of Community Battery Storage for Peer-to-Peer Energy Sharing

Bachelor’s thesis by **Andreas Schriefl**, supervised by **Prof. Wilfried Elmenreich** at the Institute of Networked and Embedded Systems, Alpen-Adria-Universität Klagenfurt.

How much more of a household’s surplus solar generation could its neighbours use if some of that energy were stored until they needed it? This study uses one year of measurements from an Austrian household with approximately 35 kWp of PV and a 24 kWh private battery. The producer uses its PV generation first. The simulation makes the remaining export available to the neighbours. They share it directly when their demand coincides with the surplus in the same quarter-hour. A separate community battery can store the remainder and deliver it later.

Austria’s Electricity Act provides for energy sharing through peer-to-peer agreements from 1 October 2026. The study applies that arrangement to historical demand and generation profiles. It evaluates energy delivered to neighbours and the storage capacity required. Tariffs, investment returns and effects on the local grid are discussed in the outlook. [ElWG § 68(1)](https://www.ris.bka.gv.at/NormDokument.wxe?Abfrage=Bundesnormen&Gesetzesnummer=20013066&Paragraf=68)

## Research questions

1. How much additional PV energy can a community battery deliver compared with direct sharing alone?
2. How do the number of neighbours and their heat-pump and electric-vehicle (EV) ownership affect direct sharing and delivery from storage?
3. What is the smallest tested capacity at which at least half the sampled communities reach a given share of their own maximum additional annual sharing over the tested capacity range?

## Reference case and results

Six households near the producer could realistically participate, and 32 kWh was the community battery capacity considered most practical at the site. The reference scenario represents these households using sampled demand profiles with no added heat-pump or EV charging demand. The table gives annual means across 100 sampled groups for the same producer year.

| Community battery [kWh] | Shared directly [MWh] | Delivered from storage [MWh] | Total delivered to neighbours [MWh] |
|---:|---:|---:|---:|
| 0 | 3.460 | 0.000 | 3.460 |
| 32 | 3.460 | 4.633 | 8.093 |

With 32 kWh of storage, shared PV supplied **45.48% of mean annual neighbour demand** and used **50.77% of the producer’s annual surplus**. Doubling the capacity to 64 kWh increased annual delivery from storage from **4.633 MWh** to **5.542 MWh**.

The full study covers 1 October 2025 through 30 September 2026 in Austrian local time, or 35,040 quarter-hours. It compares 4, 6, 8 and 12 neighbours at three electrification levels. Heat-pump and home EV ownership are each set to 0%, 50% or 100% according to the scenario. Each sampled community is evaluated at capacities from 0 to 128 kWh in 16 kWh steps. Reusing the same draws across scenarios allows the effect of changing capacity to be measured for exactly the same households. The first random seed is 42. A sizing threshold such as C90 measures the share of the additional energy made possible by storage. Each group’s best result over the tested capacities provides its reference value.

## Repository guide

| Thesis chapter | Repository location | What it contains |
|---|---|---|
| 3 · Measurements and data preparation | `#Data_Input/`, `VRM_Preprocessing/`, `AC_PV_Preprocessing/`, `Grid_Meter_Preprocessing/`, `Neighbour_Profile_Preprocessing/` | Acquisition scripts, alignment of producer measurements and preparation of the neighbour profile pool |
| 4 · Component models and producer simulation | `ChargeController_Modelling/`, `MultiPlus_Modelling/`, `Battery_Modelling/`, `DC_PV_Reconstruction/`, `Load_Reconstruction/`, `ESS_Simulation/` | Model identification, reconstruction of PV generation and household demand, and simulation of the producer’s available export |
| 5–6 · Community experiment and results | `Community_Load_Modelling/`, `Community_Storage/` | Paired Monte Carlo sampling, community battery dispatch, capacity sweep and sizing thresholds |

## Data sources and access

The repository contains the simulation code and selected results reported in the thesis. The producer’s PV generation, household demand, grid exchange and device time series are kept private, including their processed and reconstructed versions. Reproducing the original study year requires these local inputs. The following paths show where the scripts look for data on the machine running the simulation.

| Source | Local input folder | Data used in the study |
|---|---|---|
| Victron VRM (private) | `#Data_Input/Victron/` | Quarter-hour energy statistics and native device readings for component identification |
| Huawei FusionSolar, Fronius and Hoymiles (private) | `#Data_Input/Huawei/`, `#Data_Input/Fronius/`, `#Data_Input/Hoymiles/` | FusionSolar workbooks, the local Fronius inverter archive and Hoymiles yield counters recorded with OpenDTU and ioBroker |
| External grid meter (private) | `#Data_Input/Grid_Meter/` | Separate quarter-hour import and export workbooks |
| WPuQ v2.0 | `#Data_Input/Load_Profiles/WPuQ/` | Measured household and heat-pump demand from the same home. The study used 27 eligible pairs from 2019. [Schlemminger et al., dataset](https://doi.org/10.5281/zenodo.5642902) |
| CINES-REC-CITY | `#Data_Input/Load_Profiles/CINES-REC-CITY/` | Synthetic EV home-charging demand. The study used 17 eligible vehicle profiles. [Surmann et al., dataset](https://doi.org/10.24406/fordatis/408) |

To rebuild the neighbour profile pool, download WPuQ and CINES-REC-CITY from the publishers linked above, place them in the indicated folders and run `Neighbour_profile_preprocessing.m`.

## Using another PV installation

A scenario needs at least one quarter-hour PV generation profile. Include additional profiles for any other sources you want to model. For example, if the only inverter in the scenario feeds AC-IN, put its interval energy in `pv_ac_in_kWh` and set `pv_ac_out_kWh` and `pv_dc_corrected_kWh` to zero. Use zero for an absent source and treat gaps in an installed inverter’s record as missing data.

The supplied `AC_PV_synchronization.m` reconstructs the particular combination of Huawei, Fronius and Hoymiles inverters at the study site and expects all three preprocessing outputs. For a single-inverter study, prepare the generation profile directly for `ESS_model.m`. The Hoymiles acquisition through OpenDTU, ioBroker and SQL was specific to the Shed and Fence microinverters at this site.

Generation is one input to the producer model. The surplus available to neighbours also depends on the producer’s demand and the operation of its private battery. For a different site with a known export profile, `Community_storage_dispatch.m` can use that profile directly alongside neighbour demand and the storage parameters.

## Running the simulation with the study inputs

The sequence below describes the original installation. Use MATLAB for preprocessing, model identification and simulation. The Victron and Fronius acquisition scripts use Python 3.9 or later. Run the Fronius exporter from `#Data_Input/Fronius/` with `XlsxWriter` installed. The site’s Hoymiles exporter runs in the ioBroker JavaScript adapter. Keep the MATLAB stage folders at the repository root so each script can locate its inputs.

| Order | Run | Output used by the next stage |
|---|---|---|
| 1 | Run `VRM_API_acquisition.py --thesis`, `Fronius_archive_export.py` and the ioBroker script `export_SQL_data_iobroker.js`. Place the Huawei and grid-meter workbooks in their input folders. | Source measurements, including the native VRM readings |
| 2 | Run `VRM_API_preprocessing.m`, then `Huawei_preprocessing.m`, `Fronius_preprocessing.m` and `Hoymiles_preprocessing.m`. Follow with `AC_PV_synchronization.m` and `Grid_Meter_preprocessing.m`. | Common quarter-hour series for VRM, AC-coupled PV and grid exchange |
| 3 | Run `ChargeController_model_identification.m`, `MultiPlus_model_identification.m` and `Battery_model_identification.m`. | Fitted component parameters. MultiPlus identification loads the fitted charge-controller parameters. |
| 4 | Run `DC_PV_reconstruction.m`, `Load_reconstruction.m` and `ESS_simulation.m`, in that order. | Reconstructed producer inputs and the export available for community sharing |
| 5 | Run `Neighbour_profile_preprocessing.m`, `Community_calendar_validation.m` and `Community_scenario_analysis.m`, in that order. | Profile libraries, calendar maps and paired community realisations |
| 6 | Run `Community_storage_sizing.m`. | Annual sharing by scenario and capacity, percentile ranges, sizing thresholds and capacity curves |

For a local rerun, the capacity sweep can start from two intermediate files from the same study run. Both are held separately from the public code.

- `ESS_Simulation/ess_results/ESS_simulation_results.mat`
- `Community_Load_Modelling/community_load_results/scenarios/Community_scenario_results.mat`

```matlab
run('Community_Storage/Community_storage_sizing.m')
```

## Licences

**Simulation software.** Andreas Schriefl’s simulation and acquisition code is licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE.md).

Required Notice: Copyright 2026 Andreas Schriefl (https://github.com/smartgrids-aau/p2p-community-battery)

**Thesis.** © 2026 Andreas Schriefl. The author’s original thesis text and figures may be shared and adapted for noncommercial purposes with appropriate credit, a link to the licence and an indication of any changes. Third-party material and external datasets retain their respective terms. [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/)

## Citing the simulation software

Please cite Andreas Schriefl’s simulation software when you publish results obtained with it or discuss its implementation. Include the version or Git commit used so that readers can identify the code behind your results. [Software citation](CITATION.cff)
