# RomRaider definitions

SubieScope uses separately obtained RomRaider logger and ECU definition files for legacy SSM logging and ROM editing. The repository and distribution packages exclude the definition XMLs. The original notices, warranties and terms in the file headers apply to the downloaded data.

| Definition | Use | Source |
| --- | --- | --- |
| `logger_METRIC_EN_v370.xml` | SSM logger parameters and ECU-specific extended channels, metric English v3.70 | [RomRaider’s logger archive](https://www.romraider.com/forum/download/file.php?id=38909) |
| `ecu_defs.xml` | Maps, axes and scaling in the ROM editor, standard units | [RomRaider/SubaruDefs at `9b2992e`](https://github.com/RomRaider/SubaruDefs/blob/9b2992eba8133fe5338b89aa77b22c1bb14d6507/RomRaider/ecu/standard/ecu_defs.xml) |

The checked logger file has SHA-256 `1fb44a6438bf64979ea44e4302306d598da3bd33009da13cf383d7acaa5a964c` with LF line endings. The standard-unit ECU definition file has Git blob ID `060332ec` (abbreviated). The build and runtime verify the downloaded definitions.

The development and CI download can use a mirror if the forum download fails. The same SHA-256 check applies to either source. [Pinned logger mirror](https://github.com/zhuker/dash22b/blob/3a9f6fa45a2a2885733fca185ae2c2490338dac0/app/src/main/assets/logger_METRIC_EN_v370.xml)

These definitions are the work of [RomRaider](https://github.com/RomRaider/RomRaider), its contributors and the Subaru tuning community, including the contributors to [Merp/SubaruDefs](https://github.com/Merp/SubaruDefs). The RomRaider application is GPLv2. Consult the respective source for the terms of each definition file.
