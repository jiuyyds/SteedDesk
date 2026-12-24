type Point = [number, number];
type Size = { width: number; height: number };
type Query = { type: "query_pointer_position"; id: number; follow: true };
export type PointerSample = {
  id?: number;
  follow?: boolean;
  x?: number;
  y?: number;
  width?: number;
  height?: number;
};

export function videoRect(stage: Size, video: Size) {
  const scale = Math.min(stage.width / video.width, stage.height / video.height);
  const width = video.width * scale;
  const height = video.height * scale;
  return { x: (stage.width - width) / 2, y: (stage.height - height) / 2, width, height };
}

export function createHostPointer(send: (query: Query) => void, draw: (point: Point | null) => void) {
  let enabled = false;
  let locked = false;
  let id = 0;
  let subscribed = false;
  let previous: Point | null = null;
  let visible: Point | null = null;
  let resume: ReturnType<typeof setTimeout> | undefined;

  function pause(hide: boolean) {
    clearTimeout(resume);
    subscribed = false;
    previous = null;
    if (hide && visible) {
      visible = null;
      draw(null);
    }
  }

  function subscribe() {
    pause(!enabled || locked);
    if (enabled && !locked) {
      id = (id + 1) >>> 0;
      subscribed = true;
      send({ type: "query_pointer_position", id, follow: true });
    }
  }

  return {
    enable(value: boolean) {
      if (enabled === value) return;
      enabled = value;
      subscribe();
    },
    lock(value: boolean) {
      if (locked === value) return;
      locked = value;
      subscribe();
    },
    local(kind: "move" | "button", pressed: boolean) {
      if (!enabled || locked) return null;
      // Keep clicks at the displayed arrow until the OS pointer actually moves.
      pause(kind === "move");
      if (!pressed) resume = setTimeout(subscribe, 100);
      return visible;
    },
    redraw() {
      if (visible) draw(visible);
    },
    receive({ id: sampleID, follow, x, y, width, height }: PointerSample) {
      if (!subscribed || id !== sampleID || follow !== true) return;
      if (typeof x !== "number" || typeof y !== "number" ||
          typeof width !== "number" || typeof height !== "number" ||
          !Number.isFinite(width) || !Number.isFinite(height) ||
          !(x >= 0 && x < width && y >= 0 && y < height)) return;
      // The first reply often echoes our last input. Keep the native cursor
      // until the host moves independently of the local mouse.
      const last = previous ?? visible;
      previous = [x / width, y / height];
      if (!last || (previous[0] === last[0] && previous[1] === last[1])) return;
      visible = previous;
      draw(visible);
    },
  };
}
