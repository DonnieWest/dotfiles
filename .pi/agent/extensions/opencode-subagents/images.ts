import { getPngDimensions } from "@earendil-works/pi-tui";

const KITTY_PREFIX = "\x1b_G";
const ITERM2_PREFIX = "\x1b]1337;File=";
const KITTY_HEAD = /\x1b_G([^;]*);([A-Za-z0-9+/=]{0,64})/;
// Kitty placements only reach this far below their line; tallest images pi renders are well under it.
const MAX_IMAGE_ROWS = 200;

export function isImageLine(line: string): boolean {
	return line.includes(KITTY_PREFIX) || line.includes(ITERM2_PREFIX);
}

function stripImages(line: string): string {
	return line.replace(/\x1b_G[^\x1b]*\x1b\\/g, "").replace(/(?:\x1b\[\d+A)?\x1b\]1337;File=[^\x07]*\x07/g, "");
}

function kittyRows(line: string): number | undefined {
	const controls = KITTY_HEAD.exec(line)?.[1];
	const rows = controls ? /(?:^|,)r=(\d+)(?:,|$)/.exec(controls)?.[1] : undefined;
	return rows === undefined ? undefined : Number.parseInt(rows, 10);
}

/** Shows rows `hidden .. hidden + visible` of a Kitty image; drops the image when its pixel size is unreadable. */
function cropKitty(line: string, hidden: number, visible: number): string {
	const match = KITTY_HEAD.exec(line);
	const rows = kittyRows(line);
	if (!match || rows === undefined || visible <= 0 || hidden >= rows) return stripImages(line);
	const shown = Math.min(visible, rows - hidden);
	if (hidden === 0 && shown === rows) return line;
	const heightPx = getPngDimensions(match[2] ?? "")?.heightPx;
	if (!heightPx) return stripImages(line);
	const sourceY = Math.floor((heightPx * hidden) / rows);
	const sourceEnd = Math.ceil((heightPx * (hidden + shown)) / rows);
	const controls = (match[1] ?? "").split(",").filter((control) => !/^[yhr]=/.test(control));
	controls.push(`y=${sourceY}`, `h=${Math.max(1, Math.min(heightPx, sourceEnd) - sourceY)}`, `r=${shown}`);
	return `${line.slice(0, match.index)}${KITTY_PREFIX}${controls.join(",")};${line.slice(match.index + 3 + (match[1] ?? "").length + 1)}`;
}

/**
 * Returns `lines[start .. start + height]` with inline images confined to that window: Kitty images
 * are cropped at both edges, and iTerm2 images, which cannot be cropped, are dropped unless whole.
 */
export function sliceWithImages(lines: readonly string[], start: number, height: number): string[] {
	const visible = lines.slice(start, start + height);
	for (let row = 0; row < visible.length; row++) {
		const line = visible[row] ?? "";
		if (!isImageLine(line)) continue;
		if (line.includes(KITTY_PREFIX)) {
			visible[row] = cropKitty(line, 0, visible.length - row);
		} else {
			const up = /\x1b\[(\d+)A\x1b\]1337;File=/.exec(line)?.[1];
			if (row - (up ? Number.parseInt(up, 10) : 0) < 0) visible[row] = stripImages(line);
		}
	}
	for (let index = start - 1; index >= Math.max(0, start - MAX_IMAGE_ROWS); index--) {
		const line = lines[index] ?? "";
		if (!line.includes(KITTY_PREFIX)) continue;
		const hidden = start - index;
		if (hidden < (kittyRows(line) ?? 0) && visible.length > 0) visible[0] = cropKitty(line, hidden, visible.length);
		break;
	}
	return visible;
}
