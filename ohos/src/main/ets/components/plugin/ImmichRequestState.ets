import { common } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
import preferences from '@ohos.data.preferences';

export interface ImmichTlsState {
  caBundlePath: string;
  certPath: string;
  keyPath: string;
  certType: string;
  keyPassword: string;
}

interface StoredRequestCookie {
  name: string;
  value: string;
  domain: string;
  path: string;
  expiresAt?: number;
  secure: boolean;
  httpOnly: boolean;
}

interface ParsedRequestUrl {
  host: string;
  path: string;
  secure: boolean;
}

export class ImmichRequestState {
  private static readonly TAG: string = "ImmichRequestState";
  private static readonly PREF_NAME: string = "Immich::ClientCert";
  private static readonly KEY_HEADERS: string = "requestHeaders";
  private static readonly KEY_COOKIES: string = "cookies";
  private static readonly KEY_CERT_PATH: string = "certPath";
  private static readonly KEY_KEY_PATH: string = "keyPath";
  private static readonly KEY_CERT_TYPE: string = "certType";
  private static readonly KEY_KEY_PASSWORD: string = "keyPassword";
  private static readonly CA_BUNDLE_FILE_NAME: string = "ca_bundle.pem";

  public static applyToHeaders(
    context: common.ApplicationContext | undefined,
    headers: Record<string, string>,
    requestUrl: string
  ): Record<string, string> {
    if (context === undefined) {
      return headers;
    }

    const options: preferences.Options = { name: ImmichRequestState.PREF_NAME };
    const pref = preferences.getPreferencesSync(context, options);
    const mergedHeaders = ImmichRequestState.mergeStoredHeaders(
      headers,
      pref.getSync(ImmichRequestState.KEY_HEADERS, "") as string
    );

    const cookie = ImmichRequestState.buildStoredCookieHeader(
      pref.getSync(ImmichRequestState.KEY_COOKIES, "") as string,
      requestUrl
    );
    if (cookie === undefined || cookie.length === 0) {
      return mergedHeaders;
    }

    const existingCookie = mergedHeaders["Cookie"] ?? mergedHeaders["cookie"];
    const effectiveHeaders = ImmichRequestState.copyHeadersWithout(mergedHeaders, "cookie");
    effectiveHeaders["Cookie"] = existingCookie !== undefined && existingCookie.length > 0
      ? `${existingCookie}; ${cookie}`
      : cookie;
    return effectiveHeaders;
  }

  public static loadTlsState(
    context: common.ApplicationContext | undefined
  ): ImmichTlsState {
    if (context === undefined) {
      return ImmichRequestState.emptyTlsState();
    }

    const options: preferences.Options = { name: ImmichRequestState.PREF_NAME };
    const pref = preferences.getPreferencesSync(context, options);
    const certPath = pref.getSync(ImmichRequestState.KEY_CERT_PATH, "") as string;
    const keyPath = pref.getSync(ImmichRequestState.KEY_KEY_PATH, "") as string;
    const caBundlePath = `${context.filesDir}/ssl_client_cert/${ImmichRequestState.CA_BUNDLE_FILE_NAME}`;

    return {
      caBundlePath: ImmichRequestState.safeAccess(caBundlePath) ? caBundlePath : "",
      certPath: ImmichRequestState.safeAccess(certPath) ? certPath : "",
      keyPath: ImmichRequestState.safeAccess(keyPath) ? keyPath : "",
      certType: pref.getSync(ImmichRequestState.KEY_CERT_TYPE, "P12") as string,
      keyPassword: pref.getSync(ImmichRequestState.KEY_KEY_PASSWORD, "") as string,
    };
  }

  private static emptyTlsState(): ImmichTlsState {
    return {
      caBundlePath: "",
      certPath: "",
      keyPath: "",
      certType: "",
      keyPassword: "",
    };
  }

  private static safeAccess(path: string): boolean {
    if (path.length === 0) {
      return false;
    }
    try {
      return fs.accessSync(path);
    } catch (_) {
      return false;
    }
  }

  private static mergeStoredHeaders(
    headers: Record<string, string>,
    headersJson: string
  ): Record<string, string> {
    const mergedHeaders = ImmichRequestState.copyHeadersWithout(headers, "");
    if (headersJson.length === 0) {
      return mergedHeaders;
    }

    try {
      const storedHeaders = JSON.parse(headersJson) as Record<string, string>;
      Object.keys(storedHeaders).forEach((key) => {
        if (mergedHeaders[key] === undefined) {
          mergedHeaders[key] = storedHeaders[key];
        }
      });
    } catch (err) {
      console.error(ImmichRequestState.TAG, `Failed to parse stored request headers: ${err}`);
    }
    return mergedHeaders;
  }

  private static buildStoredCookieHeader(
    cookiesJson: string,
    requestUrl: string
  ): string | undefined {
    if (cookiesJson.length === 0) {
      return undefined;
    }

    const parsedUrl = ImmichRequestState.parseRequestUrl(requestUrl);
    if (parsedUrl === undefined) {
      return undefined;
    }

    let cookies: StoredRequestCookie[] = [];
    try {
      cookies = JSON.parse(cookiesJson) as StoredRequestCookie[];
    } catch (err) {
      console.error(ImmichRequestState.TAG, `Failed to parse stored cookies: ${err}`);
      return undefined;
    }

    const now = Date.now();
    const cookieParts: string[] = [];
    cookies.forEach((cookie) => {
      if (cookie.expiresAt !== undefined && cookie.expiresAt <= now) {
        return;
      }
      if (cookie.secure && !parsedUrl.secure) {
        return;
      }
      if (!ImmichRequestState.domainMatches(parsedUrl.host, cookie.domain)) {
        return;
      }
      if (!ImmichRequestState.pathMatches(parsedUrl.path, cookie.path)) {
        return;
      }
      cookieParts.push(`${cookie.name}=${cookie.value}`);
    });

    return cookieParts.length > 0 ? cookieParts.join("; ") : undefined;
  }

  private static copyHeadersWithout(
    headers: Record<string, string>,
    lowerCaseName: string
  ): Record<string, string> {
    const result: Record<string, string> = {};
    Object.keys(headers).forEach((key) => {
      if (lowerCaseName.length === 0 || key.toLowerCase() !== lowerCaseName) {
        result[key] = headers[key];
      }
    });
    return result;
  }

  private static parseRequestUrl(requestUrl: string): ParsedRequestUrl | undefined {
    const schemeEnd = requestUrl.indexOf("://");
    if (schemeEnd < 0) {
      return undefined;
    }

    const secure = requestUrl.substring(0, schemeEnd).toLowerCase() === "https";
    const authorityStart = schemeEnd + 3;
    let authorityEnd = requestUrl.length;
    const slashIndex = requestUrl.indexOf("/", authorityStart);
    const queryIndex = requestUrl.indexOf("?", authorityStart);
    const fragmentIndex = requestUrl.indexOf("#", authorityStart);
    if (slashIndex >= 0 && slashIndex < authorityEnd) {
      authorityEnd = slashIndex;
    }
    if (queryIndex >= 0 && queryIndex < authorityEnd) {
      authorityEnd = queryIndex;
    }
    if (fragmentIndex >= 0 && fragmentIndex < authorityEnd) {
      authorityEnd = fragmentIndex;
    }

    let host = requestUrl.substring(authorityStart, authorityEnd);
    const userInfoIndex = host.lastIndexOf("@");
    if (userInfoIndex >= 0) {
      host = host.substring(userInfoIndex + 1);
    }
    if (host.startsWith("[")) {
      const bracketEnd = host.indexOf("]");
      if (bracketEnd > 0) {
        host = host.substring(1, bracketEnd);
      }
    } else {
      const portIndex = host.indexOf(":");
      if (portIndex >= 0) {
        host = host.substring(0, portIndex);
      }
    }
    host = host.toLowerCase();
    if (host.length === 0) {
      return undefined;
    }

    let path = "/";
    if (slashIndex >= 0) {
      let pathEnd = requestUrl.length;
      if (queryIndex >= 0 && queryIndex > slashIndex && queryIndex < pathEnd) {
        pathEnd = queryIndex;
      }
      if (fragmentIndex >= 0 && fragmentIndex > slashIndex && fragmentIndex < pathEnd) {
        pathEnd = fragmentIndex;
      }
      path = requestUrl.substring(slashIndex, pathEnd);
    }

    return { host: host, path: path, secure: secure };
  }

  private static domainMatches(requestHost: string, cookieDomain: string): boolean {
    const normalizedDomain = cookieDomain.startsWith(".")
      ? cookieDomain.substring(1).toLowerCase()
      : cookieDomain.toLowerCase();
    return requestHost === normalizedDomain || requestHost.endsWith(`.${normalizedDomain}`);
  }

  private static pathMatches(requestPath: string, cookiePath: string): boolean {
    const normalizedPath = cookiePath.length > 0 ? cookiePath : "/";
    return requestPath === normalizedPath ||
      requestPath.startsWith(normalizedPath.endsWith("/") ? normalizedPath : `${normalizedPath}/`);
  }
}
