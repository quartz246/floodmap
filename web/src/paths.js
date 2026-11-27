// Where files live. App shell under /app/ (Vite base); packs and the national basemap at the site root.
export const BASE = import.meta.env.BASE_URL;
export const DATA = `${BASE}data/`;
export const HOST = new URL('/', location.href).href;
