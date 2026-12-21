import "phoenix_html";
import { Socket } from "phoenix";
import { LiveSocket } from "phoenix_live_view";

const MseCamera = {
  mounted() {
    this.printerId = this.el.dataset.printerId;
    this.video = this.el.querySelector("video");
    this.fallbackImg = this.el.querySelector("img[data-fallback]");
    this.badge = this.el.querySelector("[data-cam-mode]");
    this.errorBox = this.el.querySelector("[data-cam-error]");
    this.queue = [];
    this.sb = null;
    this.ms = null;
    this.ws = null;
    this.objectUrl = null;
    this.initPending = false;
    this.watchdog = null;

    this.handleEvent("camera_reconnect", () => {
      this.cleanup();
      this.clearError();
      this.showVideoLayer();
      if (this.badge) this.badge.textContent = "connecting";
      this.connect();
    });

    this.handleEvent("camera_ensure_connected", () => {
      this.showVideoLayer();
      if (!this.ws || this.ws.readyState === WebSocket.CLOSED || this.ws.readyState === WebSocket.CLOSING) {
        this.cleanup();
        this.clearError();
        if (this.badge) this.badge.textContent = "connecting";
        this.connect();
      } else {
        this.clearError();
      }
    });

    this.handleEvent("camera_stop", () => this.stopStream());
  },

  destroyed() {
    this.cleanup();
  },

  showVideoLayer() {
    if (this.video) this.video.classList.remove("hidden");
    if (this.fallbackImg) {
      this.fallbackImg.removeAttribute("src");
      this.fallbackImg.classList.add("hidden");
    }
  },

  resetMediaSource() {
    if (this.watchdog) {
      clearInterval(this.watchdog);
      this.watchdog = null;
    }
    if (this.sb) {
      try {
        if (this.ms && this.ms.readyState === "open") {
          this.ms.removeSourceBuffer(this.sb);
        }
      } catch (_) {}
      this.sb = null;
    }
    if (this.ms && this.ms.readyState === "open") {
      try { this.ms.endOfStream(); } catch (_) {}
    }
    if (this.objectUrl) {
      try { URL.revokeObjectURL(this.objectUrl); } catch (_) {}
      this.objectUrl = null;
    }
    this.ms = null;
    this.queue = [];
    this.initPending = false;
  },

  cleanup() {
    if (this.ws) {
      this.ws.onmessage = null;
      this.ws.onerror = null;
      this.ws.onclose = null;
      try { this.ws.close(); } catch (_) {}
      this.ws = null;
    }
    this.resetMediaSource();
  },

  stopStream() {
    this.cleanup();
    if (this.video) {
      try { this.video.pause(); } catch (_) {}
      this.video.removeAttribute("src");
      this.video.load();
    }
    if (this.fallbackImg) {
      this.fallbackImg.removeAttribute("src");
      this.fallbackImg.classList.add("hidden");
    }
    if (this.errorBox) {
      this.errorBox.textContent = "Camera stopped — click Start to resume";
      this.errorBox.classList.remove("hidden");
    }
    if (this.badge) this.badge.textContent = "stopped";
  },

  showStatus(message) {
    if (this.errorBox) {
      this.errorBox.textContent = message || "Reconnecting…";
      this.errorBox.classList.remove("hidden");
    }
    if (this.badge) this.badge.textContent = "retrying";
  },

  showError(message) {
    if (this.errorBox) {
      this.errorBox.textContent = message || "Camera unavailable";
      this.errorBox.classList.remove("hidden");
    }
    if (this.badge) this.badge.textContent = "error";
  },

  clearError() {
    if (this.errorBox) {
      this.errorBox.textContent = "";
      this.errorBox.classList.add("hidden");
    }
  },

  fallbackToMjpeg() {
    this.cleanup();
    this.clearError();
    if (this.video) this.video.classList.add("hidden");
    if (this.fallbackImg) {
      this.fallbackImg.src = `/camera/${this.printerId}/stream`;
      this.fallbackImg.classList.remove("hidden");
    }
    if (this.badge) this.badge.textContent = "MJPEG";
  },

  connect() {
    if (!("MediaSource" in window) || !this.video) {
      this.fallbackToMjpeg();
      return;
    }
    const proto = window.location.protocol === "https:" ? "wss:" : "ws:";
    const url = `${proto}//${window.location.host}/camera/${this.printerId}/fmp4`;
    const ws = new WebSocket(url);
    ws.binaryType = "arraybuffer";
    this.ws = ws;

    ws.onmessage = (ev) => {
      if (typeof ev.data === "string") {
        let msg;
        try { msg = JSON.parse(ev.data); } catch (_) { return; }
        if (msg.type === "unsupported") {
          this.fallbackToMjpeg();
        } else if (msg.type === "stopped") {
          this.stopStream();
        } else if (msg.type === "status") {
          this.showStatus(msg.message);
        } else if (msg.type === "error") {
          this.showError(msg.message);
        } else if (msg.type === "init" && msg.codec) {
          this.clearError();
          this.showVideoLayer();
          this.setupMediaSource(msg.codec);
        }
      } else if (ev.data instanceof ArrayBuffer) {
        this.enqueue(new Uint8Array(ev.data));
      }
    };

    ws.onerror = () => {
      this.showError("Camera connection error — click Start to reconnect");
    };

    ws.onclose = () => {
      if (this.badge && (this.badge.textContent === "connecting" || this.badge.textContent === "fMP4")) {
        this.badge.textContent = "closed";
      }
    };
  },

  setupMediaSource(codec) {
    const mime = `video/mp4; codecs="${codec}"`;
    if (!MediaSource.isTypeSupported(mime)) {
      this.fallbackToMjpeg();
      return;
    }
    this.resetMediaSource();
    this.initPending = true;
    this.ms = new MediaSource();
    this.objectUrl = URL.createObjectURL(this.ms);
    this.video.src = this.objectUrl;

    const currentMs = this.ms;
    currentMs.addEventListener("sourceopen", () => {
      if (this.ms !== currentMs) return;
      try {
        this.sb = currentMs.addSourceBuffer(mime);
        this.sb.mode = "segments";
        this.sb.addEventListener("updateend", () => this.onUpdateEnd());
        if (this.badge) this.badge.textContent = "fMP4";
        this.startWatchdog();
        this.flush();
      } catch (_) {
        this.showError("Decoder init failed — click Reset");
      }
    });
  },

  startWatchdog() {
    if (this.watchdog) clearInterval(this.watchdog);
    this.watchdog = setInterval(() => {
      if (!this.video || !this.video.buffered || this.video.buffered.length === 0) return;
      const b = this.video.buffered;
      const lastIdx = b.length - 1;
      const start = b.start(lastIdx);
      const end = b.end(lastIdx);
      if (this.video.currentTime < start || end - this.video.currentTime > 1.5) {
        try { this.video.currentTime = Math.max(start, end - 0.15); } catch (_) {}
      }
      if (this.video.paused && this.video.readyState >= 2) {
        this.video.play().catch(() => {});
      }
    }, 1000);
  },

  onUpdateEnd() {
    if (!this.video || !this.sb) return;
    const b = this.video.buffered;
    if (b && b.length > 0) {
      const lastIdx = b.length - 1;
      const start = b.start(lastIdx);
      const end = b.end(lastIdx);

      if (this.video.currentTime < start || end - this.video.currentTime > 1.2) {
        try { this.video.currentTime = Math.max(start, end - 0.15); } catch (_) {}
      }

      if (this.video.paused) {
        this.video.play().catch(() => {});
      }

      if (end - b.start(0) > 15 && !this.sb.updating) {
        try {
          this.sb.remove(0, end - 5);
          return;
        } catch (_) {}
      }
    }
    this.flush();
  },

  enqueue(chunk) {
    if (this.queue.length > 40) {
      if (this.initPending && this.queue.length > 1) {
        this.queue.splice(1, 1);
      } else if (!this.initPending) {
        this.queue.shift();
      }
    }
    this.queue.push(chunk);
    this.flush();
  },

  flush() {
    if (!this.sb || this.sb.updating || this.queue.length === 0) return;
    const next = this.queue.shift();
    try {
      this.sb.appendBuffer(next);
      this.initPending = false;
    } catch (err) {
      if (err && err.name === "QuotaExceededError" && this.video.buffered.length > 0 && !this.sb.updating) {
        this.queue.unshift(next);
        const end = this.video.buffered.end(this.video.buffered.length - 1);
        try {
          this.sb.remove(0, Math.max(0, end - 2));
          return;
        } catch (_) {}
      }
      this.queue = [];
      this.showError("Video buffer error — click Reset");
    }
  }
};

const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content");
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: { _csrf_token: csrfToken },
  hooks: { MseCamera }
});

liveSocket.connect();
window.liveSocket = liveSocket;
