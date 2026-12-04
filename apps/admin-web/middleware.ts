import { NextResponse } from 'next/server';
import type { NextRequest } from 'next/server';

const CUSTOMER_DOMAIN = 'devoluciones.speedwear.es';
const CREW_DOMAIN = 'crew.speedwear.es';
const MARKETING_DOMAIN = 'marketing.speedwear.es';

// Routes that don't require auth
const PUBLIC_PATHS = ['/login', '/devoluciones', '/crew'];

/** The cookie outlives the 8 h JWT, so an expired or unreadable token counts as logged out; otherwise /login bounces straight back to an admin page that can't load. */
function liveToken(request: NextRequest) {
  const token = request.cookies.get('admin-token')?.value;
  if (!token) return null;
  try {
    const payload = JSON.parse(atob(token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')));
    return typeof payload.exp !== 'number' || payload.exp * 1000 > Date.now() ? token : null;
  } catch {
    return null;
  }
}

export function middleware(request: NextRequest) {
  const host = request.headers.get('host') ?? '';
  const { pathname } = request.nextUrl;

  // ── Crew recruitment domain (public form) ──
  if (host === CREW_DOMAIN) {
    if (pathname === '/crew') return NextResponse.next();
    const url = request.nextUrl.clone();
    url.pathname = '/crew';
    return NextResponse.redirect(url);
  }

  // ── Email marketing domain: only the marketing portal and its login ──
  if (host === MARKETING_DOMAIN && !['/marketing', '/login', '/icon.svg'].includes(pathname)) {
    const url = request.nextUrl.clone();
    url.pathname = '/marketing';
    url.search = '';
    return NextResponse.redirect(url);
  }

  // ── Customer-facing domain ──
  if (host === CUSTOMER_DOMAIN) {
    // Allow /devoluciones (public portal)
    if (pathname === '/devoluciones') return NextResponse.next();
    // Allow /admin/* and /login (auth protection handled below)
    if (pathname.startsWith('/admin') || pathname.startsWith('/login')) {
      // fall through to auth check below
    } else {
      // Redirect everything else to /devoluciones
      const url = request.nextUrl.clone();
      url.pathname = '/devoluciones';
      return NextResponse.redirect(url);
    }
  }

  // ── Admin domain: protect all routes except public paths ──
  const token = liveToken(request);
  const isPublic = PUBLIC_PATHS.some(p => pathname === p || pathname.startsWith(p + '/'));
  let response = NextResponse.next();
  if (!isPublic && !token) {
    const loginUrl = request.nextUrl.clone();
    loginUrl.pathname = '/login';
    response = NextResponse.redirect(loginUrl);
  } else if (pathname === '/login' && token) {
    // Already logged in and visiting /login, redirect to admin
    const adminUrl = request.nextUrl.clone();
    adminUrl.pathname = host === MARKETING_DOMAIN ? '/marketing' : '/admin/devoluciones';
    response = NextResponse.redirect(adminUrl);
  }
  if (!token && request.cookies.has('admin-token')) response.cookies.delete('admin-token');
  return response;
}

export const config = {
  matcher: ['/((?!_next/static|_next/image|favicon.ico).*)'],
};
