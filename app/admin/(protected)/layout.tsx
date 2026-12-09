import type { ReactNode } from "react";

import { ToastProvider } from "@/components/admin/toast";
import { requireAdminPage } from "@/lib/admin/auth";

export default async function ProtectedAdminLayout({
  children,
}: Readonly<{ children: ReactNode }>) {
  await requireAdminPage();
  return <ToastProvider>{children}</ToastProvider>;
}
