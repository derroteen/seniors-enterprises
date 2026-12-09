"use client";

import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";

import { StatusIcon } from "@/components/ui/status-message";

type ToastTone = "success" | "error";

interface ToastData {
  id: number;
  tone: ToastTone;
  message: string;
}

interface ToastContextValue {
  success: (message: string) => void;
  error: (message: string) => void;
  dismiss: (id: number) => void;
}

const ToastContext = createContext<ToastContextValue | null>(null);

const MAX_VISIBLE = 3;
const EXIT_MS = 180;
const SUCCESS_MS = 4_000;
const ERROR_MS = 8_000;

function ToastCard({
  toast,
  onDismiss,
}: {
  toast: ToastData;
  onDismiss: (id: number) => void;
}) {
  const duration = toast.tone === "error" ? ERROR_MS : SUCCESS_MS;
  const [entered, setEntered] = useState(false);
  const [leaving, setLeaving] = useState(false);
  const timerRef = useRef<number | null>(null);
  const remainingRef = useRef(duration);
  const startedAtRef = useRef(0);
  const finishedRef = useRef(false);

  const dismiss = useCallback(() => {
    if (finishedRef.current) {
      return;
    }
    finishedRef.current = true;
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
    setLeaving(true);
    window.setTimeout(() => onDismiss(toast.id), EXIT_MS);
  }, [onDismiss, toast.id]);

  const schedule = useCallback(
    (ms: number) => {
      if (timerRef.current !== null) {
        window.clearTimeout(timerRef.current);
      }
      remainingRef.current = ms;
      startedAtRef.current = Date.now();
      timerRef.current = window.setTimeout(dismiss, ms);
    },
    [dismiss],
  );

  useEffect(() => {
    const frame = requestAnimationFrame(() => setEntered(true));
    // Mount-only: arm the auto-dismiss timer once per toast.
    schedule(duration);
    return () => {
      cancelAnimationFrame(frame);
      if (timerRef.current !== null) {
        window.clearTimeout(timerRef.current);
      }
    };
  }, [schedule, duration]);

  function handleMouseEnter() {
    if (timerRef.current === null) {
      return;
    }
    window.clearTimeout(timerRef.current);
    timerRef.current = null;
    remainingRef.current = Math.max(
      0,
      remainingRef.current - (Date.now() - startedAtRef.current),
    );
  }

  function handleMouseLeave() {
    if (finishedRef.current) {
      return;
    }
    schedule(remainingRef.current);
  }

  const isError = toast.tone === "error";

  return (
    <div
      role={isError ? "alert" : "status"}
      aria-live={isError ? "assertive" : "polite"}
      onMouseEnter={handleMouseEnter}
      onMouseLeave={handleMouseLeave}
      className={`pointer-events-auto flex w-full items-start gap-2 rounded-xl border p-3 shadow-lg transition duration-200 ease-out motion-reduce:transition-none ${
        isError
          ? "border-danger-border bg-danger-bg text-danger"
          : "border-success-border bg-success-bg text-success"
      } ${entered && !leaving ? "translate-y-0 opacity-100" : "translate-y-2 opacity-0"}`}
    >
      <StatusIcon tone={isError ? "danger" : "success"} />
      <p className="min-w-0 flex-1 text-sm font-medium">{toast.message}</p>
      <button
        type="button"
        onClick={dismiss}
        aria-label="Dismiss notification"
        className="-mr-1 -mt-1 inline-flex size-8 shrink-0 items-center justify-center rounded-md opacity-70 hover:opacity-100 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-current"
      >
        <span aria-hidden="true" className="text-base leading-none">
          ×
        </span>
      </button>
    </div>
  );
}

export function ToastProvider({ children }: { children: ReactNode }) {
  const [toasts, setToasts] = useState<ToastData[]>([]);
  const idRef = useRef(0);

  const push = useCallback((tone: ToastTone, message: string) => {
    idRef.current += 1;
    const id = idRef.current;
    setToasts((current) => [
      ...current.slice(-(MAX_VISIBLE - 1)),
      { id, tone, message },
    ]);
  }, []);

  const success = useCallback(
    (message: string) => push("success", message),
    [push],
  );
  const error = useCallback(
    (message: string) => push("error", message),
    [push],
  );
  const dismiss = useCallback((id: number) => {
    setToasts((current) => current.filter((toast) => toast.id !== id));
  }, []);

  return (
    <ToastContext.Provider value={{ success, error, dismiss }}>
      {children}
      <div className="pointer-events-none fixed inset-x-3 top-[calc(env(safe-area-inset-top)_+_0.75rem)] z-50 flex flex-col gap-2 sm:inset-x-auto sm:bottom-[calc(env(safe-area-inset-bottom)_+_1rem)] sm:right-4 sm:top-auto sm:w-96">
        {toasts.map((toast) => (
          <ToastCard key={toast.id} toast={toast} onDismiss={dismiss} />
        ))}
      </div>
    </ToastContext.Provider>
  );
}

export function useToast() {
  const context = useContext(ToastContext);
  if (!context) {
    throw new Error("useToast must be used within a ToastProvider.");
  }
  return context;
}
