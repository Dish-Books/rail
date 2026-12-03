const SAME_DROP_MS = 5000;

export function describeDrop(drop, now) {
  const since = (at) => (at == null ? "-" : Math.round((drop.at - at) / 1000));

  return [
    `how=${drop.how}`,
    ...(drop.code === undefined ? [] : [`code=${drop.code}`, `clean=${drop.clean}`]),
    `ago=${Math.round((now - drop.at) / 1000)}`,
    `open=${since(drop.openedAt)}`,
    `quiet=${since(drop.receivedAt)}`,
    `sent=${since(drop.sentAt)}`,
    `visible=${drop.visible}`,
    `seen=${since(drop.visibilityAt)}`,
    `online=${drop.online}`,
    `drops=${drop.count}`
  ].join(" ");
}

export function calculateDrop(state, last, event, now) {
  if (last && last.at >= state.openedAt && now - last.at < SAME_DROP_MS) {
    const how = last.how === "heartbeat_timeout" ? last.how : event.how;
    const closed = event.how === "closed" ? { code: event.code, clean: event.clean } : {};
    return { ...last, ...closed, how };
  }

  return {
    ...event,
    at: now,
    openedAt: state.openedAt,
    receivedAt: state.receivedAt,
    sentAt: state.sentAt,
    visible: state.visible,
    visibilityAt: state.visibilityAt,
    online: state.online,
    count: (last?.count ?? 0) + 1
  };
}

export function recordDrops(win, clock = () => Date.now()) {
  const doc = win.document;
  const state = {
    openedAt: clock(),
    receivedAt: clock(),
    sentAt: null,
    visible: doc.visibilityState === "visible",
    visibilityAt: clock(),
    online: win.navigator.onLine
  };
  let last = null;

  const note = (event) => {
    state.online = win.navigator.onLine;
    last = calculateDrop(state, last, event, clock());
  };

  doc.addEventListener("visibilitychange", () => {
    state.visible = doc.visibilityState === "visible";
    state.visibilityAt = clock();
  });

  return {
    logger(kind, message) {
      if (kind === "push") state.sentAt = clock();
      else if (kind === "transport" && message.startsWith("heartbeat timeout")) note({ how: "heartbeat_timeout" });
    },

    watch(socket) {
      socket.onOpen(() => {
        state.openedAt = clock();
        state.receivedAt = clock();
      });
      socket.onMessage(() => {
        state.receivedAt = clock();
      });
      socket.onClose((event) => note({ how: "closed", code: event?.code ?? "-", clean: event?.wasClean ?? "-" }));
      socket.onError(() => note({ how: "error" }));
    },

    params() {
      return last ? { _drop: describeDrop(last, clock()) } : {};
    }
  };
}
