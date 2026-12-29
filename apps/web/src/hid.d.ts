export function hid(key: string): number | undefined;
export const buttons: readonly number[];
export function buttonChanges(
  previous: number,
  current: number,
): { code: number; down: boolean }[];
