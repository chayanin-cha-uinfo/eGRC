# Third-party components

Libraries are copied into `vendor/` (or bundled) so the site does not depend on a CDN. Dependabot
cannot see them, so check this list once a month for security releases and update by hand.

| Component | Version | File | Where to check |
|---|---|---|---|
| supabase-js | 2.120.0 | `vendor/supabase-js-2.120.0.min.js` | https://github.com/supabase/supabase-js/releases |
| Leaflet | 1.9.4 | `vendor/leaflet@1.9.4/` | https://github.com/Leaflet/Leaflet/releases |
| Leaflet.markercluster | 1.5.3 | `vendor/leaflet.markercluster@1.5.3/` | https://github.com/Leaflet/Leaflet.markercluster/releases |
| pdfmake | 0.3.16 | bundled in `pdf-forms.js` | https://github.com/bpampuch/pdfmake/releases |
| Sarabun font | (bundled) | `pdf-forms.js` | https://github.com/cadsondemak/Sarabun |
| Edge Functions: `@supabase/supabase-js` | `npm:@supabase/supabase-js@2` | `supabase/functions/*/index.ts` | Pin an exact version on the next function change |

Loaded from outside at run time: Google Fonts (IBM Plex) and map tiles from OpenStreetMap, CARTO
and Esri. These are allowed in the CSP of `index.html`.
