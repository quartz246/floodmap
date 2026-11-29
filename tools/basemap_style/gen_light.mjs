import { layers, namedFlavor } from "@protomaps/basemaps";
const style = {
  version: 8,
  glyphs: "GLYPHS_URL/{fontstack}/{range}.pbf",
  sprite: "SPRITE_URL",
  sources: { protomaps: { type: "vector", url: "PMTILES_URL", attribution: "<a href=\"https://protomaps.com\">Protomaps</a> © <a href=\"https://openstreetmap.org\">OpenStreetMap</a>" } },
  layers: layers("protomaps", namedFlavor("light"), { lang: "en" }),
};
console.log(JSON.stringify(style));
