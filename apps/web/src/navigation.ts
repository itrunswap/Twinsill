import { useEffect, useState } from "react";

export const embedded =
  new URLSearchParams(location.search).get("client") === "mobile";

export function useMobile() {
  const [narrow, set] = useState(
    () => matchMedia("(max-width: 767px)").matches,
  );
  useEffect(() => {
    const media = matchMedia("(max-width: 767px)");
    const changed = () => set(media.matches);
    media.addEventListener("change", changed);
    return () => media.removeEventListener("change", changed);
  }, []);
  return embedded || narrow;
}

export function go(path: string, replace = false) {
  const target = new URL(path, location.origin);
  if (target.origin !== location.origin) return;
  if (embedded) target.searchParams.set("client", "mobile");
  if (target.href === location.href) return;
  if (replace) history.replaceState(null, "", target);
  else history.pushState(null, "", target);
  dispatchEvent(new Event("popstate"));
  window.scrollTo(0, 0);
}

export function useRoute() {
  const [url, set] = useState(() => new URL(location.href));
  useEffect(() => {
    const changed = () => set(new URL(location.href));
    window.addEventListener("popstate", changed);
    return () => window.removeEventListener("popstate", changed);
  }, []);
  return url;
}
