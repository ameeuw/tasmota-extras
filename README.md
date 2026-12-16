### Tasmota Extras
```
.
├── apps/
│   ├── dist
│   ├── pack.sh
│   └── README.md
├── autoconfs/
│   ├── dist
│   ├── pack.sh
│   └── README.md
├── esp8266
└── README.md
```

#### /apps

Holds sources and a packing script for Tasmota applications which are packed as ".tapp" bundle.

#### /autoconfs

Holds sources for auto configurations of various devices and a packing script for Tasmota autoconfs which are packed as ".autoconf" bundle.

#### /esp8266

Holds sources for scripts and init.bat for esp8266 Tasmota projects.

#### ULP / LP core tooling

The former `/ulp` directory (the `ulp2berry` build pipeline for ULP / LP core programs, its Docker image and the examples
such as `lp_uart_sml`) now lives in its own repository, with its history: https://github.com/ameeuw/ulp2berry
