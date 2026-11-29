---
title: "Weather Radar Data"
source: "https://developer.x-plane.com/article/weather-radar-data/"
author:
published: 2016-04-23
created: 2026-11-29
description: "Detail of the weather-radar data sent by UDP."
tags:
  - "clippings"
---
A UDP output from X-Plane to drive you own weather radar display… perhaps for your own moving map!

Send the following data to X-Plane’s IP address by UDP into port 49,000:

The 5 chars “RADR” (four chars plus a NULL at the end!) followed by a STRING (also null-terminated of course!) that lists the number of radar points per frame that you want X-Plane to send right back to you  
to drive your visual system. So send “RADR\_10\_”, where the \_ is a null, to have X-Plane send you 10 radar data points per frame.

NOTE: X-Plane will send the message right back to the IP address and port number you sent the RADR command FROM!

This is in the settings menu, internet settings screen, right-most tab for data output.

And here is the data that will come to you, with no annoying struct-alignment issues: The data is all perfectly tightly packed with no spacing.

```
the four chars RADR, and a fifth byte that is internal-use.
float lon longitude of the scan point, which X-Plane will walk around the area
float lat latitude of the scan point, which X-Plane will walk around the area
float bases_meters the cloud basees in meters MSL
float tops_meters the cloud tops in meters MSL
float clouds_ratio clouds present at this lat and lon, as seen from top looking down, ratio
float precip_ratio precip present at this lat and lon, as seen from top looking down, ratio
```

## Meta

#### Topic:

- Weather

#### Article type:

- Guide