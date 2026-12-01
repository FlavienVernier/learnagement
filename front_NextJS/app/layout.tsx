import { Suspense } from "react";
import { Geist, Geist_Mono } from "next/font/google";
import SessionWrapper from "@/lib/SessionWrapper";
import "./globals.css";


const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

export default function RootLayout({
                                     children,
                                   }: Readonly<{
  children: React.ReactNode;
}>) {
  return (
      <SessionWrapper>
          <html lang="fr">
          <body className={`${geistSans.variable} ${geistMono.variable} antialiased`}>
          {/* Suspense requis pour le build prod : des pages utilisent useSearchParams() */}
          <Suspense>{children}</Suspense>
          </body>
          </html>
      </SessionWrapper>

  );
}