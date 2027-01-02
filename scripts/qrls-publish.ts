/**
 * 用 QRls 把已签名的 QLaunch 安装包发到 R2（主源），并可选同步到 GitHub。
 * Sparkle 签名与 delta 仍由本仓库 generate_appcast 生成，这里只负责上传和改写 enclosure URL。
 */
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmdirSync } from "node:fs";
import { createPublicKey, verify } from "node:crypto";
import { basename, join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { spawnSync } from "node:child_process";

export interface IFileInput {
  data: string;
  name: string;
  edSignature?: string;
  deltaFromVersion?: string;
}

export interface IQRlsVersionResult {
  version: string;
  buildVersion?: string;
  sparkle?: {
    feedUrl?: string;
  };
  [key: string]: unknown;
}

interface ParsedSparkleItem {
  buildVersion?: string;
  shortVersion?: string;
  mainFile: {
    name: string;
    url?: string;
    sparkle?: {
      edSignature?: string;
    };
  };
  deltaFiles?: Array<{
    name: string;
    url?: string;
    deltaFromVersion?: string;
    sparkle?: {
      edSignature?: string;
      deltaFromVersion?: string;
    };
  }>;
}

let qrlsModuleCache: {
  qrls?: (options: unknown) => Promise<IQRlsVersionResult>;
} | null | undefined = undefined;

async function getQrlsModule() {
  if (qrlsModuleCache !== undefined) return qrlsModuleCache;
  try {
    // @ts-ignore
    qrlsModuleCache = await import("qrls");
  } catch {
    qrlsModuleCache = null;
  }
  return qrlsModuleCache;
}

function parseSparkleAppcast(xml: string, version: string, build: string): ParsedSparkleItem[] {
  if (!/^[0-9A-Za-z.+-]+$/.test(version) || !/^[0-9]+$/.test(build)) {
    throw new Error("无效的发布版本或 build");
  }
  if (/<!DOCTYPE/i.test(xml)) throw new Error("appcast 不允许 DOCTYPE");
  const query = (expression: string): string => {
    const result = spawnSync("/usr/bin/xmllint", ["--nonet", "--xpath", expression, "-"], {
      input: xml,
      encoding: "utf8",
    });
    if (result.status !== 0 || result.error) throw new Error("无法解析 Sparkle appcast XML");
    return result.stdout.replace(/\n$/, "");
  };
  const sparkle = "namespace-uri()='http://www.andymatuschak.org/xml-namespaces/sparkle'";
  const attr = (name: string) => `@*[local-name()='${name}' and ${sparkle}]`;
  const child = (name: string) => `*[local-name()='${name}' and ${sparkle}]`;
  const matchField = (name: string, expected: string) => {
    const enclosureAttr = `enclosure/${attr(name)}`;
    return `(${enclosureAttr}='${expected}' or (not(${enclosureAttr}) and ${child(name)}='${expected}'))`;
  };
  const root = `/rss/channel/item[${matchField("version", build)} and ${matchField("shortVersionString", version)}]`;
  const count = (path: string) => Number(query(`count(${path})`));
  const value = (path: string) => query(`string(${path})`) || undefined;
  const items: ParsedSparkleItem[] = [];
  const itemCount = count(root);
  for (let i = 1; i <= itemCount; i++) {
    const item = `(${root})[${i}]`;
    const main = `${item}/enclosure`;
    if (count(main) !== 1) continue;
    const mainUrl = value(`${main}/@url`);
    const deltas = `${item}/${child("deltas")}/enclosure`;
    const deltaFiles: NonNullable<ParsedSparkleItem["deltaFiles"]> = [];
    const deltaCount = count(deltas);
    for (let j = 1; j <= deltaCount; j++) {
      const delta = `(${deltas})[${j}]`;
      const url = value(`${delta}/@url`);
      const deltaFromVersion = value(`${delta}/${attr("deltaFrom")}`);
      deltaFiles.push({
        name: url ? basename(url) : "",
        url,
        deltaFromVersion,
        sparkle: { edSignature: value(`${delta}/${attr("edSignature")}`), deltaFromVersion },
      });
    }
    items.push({
      buildVersion: value(`${main}/${attr("version")}`) ?? value(`${item}/${child("version")}`),
      shortVersion: value(`${main}/${attr("shortVersionString")}`) ?? value(`${item}/${child("shortVersionString")}`),
      mainFile: { name: mainUrl ? basename(mainUrl) : "", url: mainUrl,
        sparkle: { edSignature: value(`${main}/${attr("edSignature")}`) } },
      deltaFiles,
    });
  }
  return items;
}

/** R2 公开访问前缀，末尾不含斜杠。 */
export const R2_ONLINE_URL = (
  process.env.R2_ONLINE_URL ?? "https://download.qzrzz.com/qlaunch"
).replace(/\/+$/, "");

/** R2 存储桶名。凭据从环境变量或 ~/.config/qrls/qrls.config.json 读取。 */
export const R2_BUCKET = process.env.R2_BUCKET ?? "qzrzz-download";

/** R2 对象键前缀。 */
export const R2_PATH = process.env.R2_PATH ?? "qlaunch";

/** 默认仍把同一份订阅同步到 GitHub，方便旧版 App 读到新 feed。 */
export const PUBLISH_GITHUB = process.env.PUBLISH_GITHUB !== "0";

/**
 * 拼接 R2 公开下载地址
 * @param fileName 对象文件名
 */
export function r2PublicUrl(fileName: string): string {
  return `${R2_ONLINE_URL}/${fileName}`;
}

/** 建议写入 Info.plist SUFeedURL 的稳定订阅地址。 */
export const SPARKLE_FEED_URL = r2PublicUrl("appcast.xml");

/** 一次发布需要的本地产物路径。 */
export interface IQrlsPublishFiles {
  dmgPath: string;
  zipPath: string;
  notesPath: string;
  appcastPath: string;
  deltaPaths: string[];
}

/** 发布身份与渠道。 */
export interface IQrlsPublishInput extends IQrlsPublishFiles {
  name: string;
  version: string;
  build: string;
  repository: string;
  changelog?: string;
  force?: boolean;
  statePath?: string;
  sparklePublicKey?: string;
}

type SparkleSignatures = {
  zipSignature: string;
  deltas: Array<{ name: string; edSignature?: string; deltaFromVersion?: string }>;
};

type PackagedAppInfo = { LSMinimumSystemVersion?: unknown; CFBundleShortVersionString?: unknown };

function runPlistTool(command: string, args: string[], input?: Buffer): Buffer {
  const result = spawnSync(command, args, { input, maxBuffer: 16 * 1024 * 1024 });
  if (result.error || result.status !== 0) throw new Error(`无法读取打包 App 信息: ${command}`);
  return result.stdout;
}

function parsePackagedInfo(plist: Buffer): PackagedAppInfo {
  const json = runPlistTool("/usr/bin/plutil", ["-convert", "json", "-o", "-", "-"], plist);
  try {
    const info = JSON.parse(json.toString("utf8"));
    if (!info || typeof info !== "object" || Array.isArray(info)) throw new Error();
    return info;
  } catch {
    throw new Error("无法解析打包 App 的 Info.plist");
  }
}

function readZipAppInfo(zipPath: string, appName: string): PackagedAppInfo {
  if (!/^[A-Za-z0-9_-]+$/.test(appName)) throw new Error("无效的 App 名称");
  const entry = `${appName}.app/Contents/Info.plist`;
  const entries = runPlistTool("/usr/bin/unzip", ["-Z1", resolve(zipPath)]).toString("utf8").split(/\r?\n/);
  if (entries.filter((name) => name === entry).length !== 1) {
    throw new Error("ZIP 必须包含唯一的 " + entry);
  }
  return parsePackagedInfo(runPlistTool("/usr/bin/unzip", ["-p", resolve(zipPath), entry]));
}

function minimumMacOS(info: PackagedAppInfo): string {
  const minimum = info.LSMinimumSystemVersion;
  if (typeof minimum !== "string" || !/^[1-9]\d*(?:\.(?:0|[1-9]\d*)){0,2}$/.test(minimum)) {
    throw new Error("打包 App 的 LSMinimumSystemVersion 无效");
  }
  return minimum;
}

export function readPackagedMinimumMacOS(zipPath: string, appName: string): string {
  return minimumMacOS(readZipAppInfo(zipPath, appName));
}

/** GitHub 优先提供 DMG，标记必须同时适用于 DMG 和 ZIP。 */
export function validatePackagedApps(zip: PackagedAppInfo, dmg: PackagedAppInfo, version: string): string {
  const minimum = minimumMacOS(zip);
  if (minimumMacOS(dmg) !== minimum) throw new Error("DMG 与 ZIP 的最低系统版本不一致");
  if (!version || zip.CFBundleShortVersionString !== version || dmg.CFBundleShortVersionString !== version) {
    throw new Error("DMG 或 ZIP 的短版本与发布版本不一致");
  }
  return minimum;
}

function readDmgAppInfo(dmgPath: string, appName: string): PackagedAppInfo {
  if (!/^[A-Za-z0-9_-]+$/.test(appName)) throw new Error("无效的 App 名称");
  const directory = mkdtempSync(join(tmpdir(), "qlaunch-dmg-"));
  const mount = join(directory, "mount");
  let attached = false;
  try {
    mkdirSync(mount);
    runPlistTool("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, "-plist", resolve(dmgPath)]);
    attached = true;
    return parsePackagedInfo(readFileSync(join(mount, `${appName}.app`, "Contents", "Info.plist")));
  } finally {
    if (attached) {
      const detach = spawnSync("/usr/bin/hdiutil", ["detach", mount], { encoding: "utf8" });
      if (detach.error || detach.status !== 0) {
        throw new Error(`无法卸载 DMG，请手动卸载 ${mount}`);
      }
    }
    // 只删除空目录，避免在挂载状态下删除卷内文件。
    if (existsSync(mount)) rmdirSync(mount);
    rmdirSync(directory);
  }
}

/** 发布说明只允许一个与打包 App 一致的独立标记行。 */
export function withMinimumMacOSMarker(changelog: string, minimum: string): string {
  const marker = `<!-- qlaunch-min-macos: ${minimum} -->`;
  const occurrences = changelog.match(/qlaunch-min-macos/gi) ?? [];
  if (occurrences.length) {
    if (occurrences.length !== 1 || !changelog.split(/\r?\n/).includes(marker)) {
      throw new Error("发布说明的 qlaunch-min-macos 标记格式错误或与打包 App 冲突");
    }
    return changelog;
  }
  return changelog.trimEnd() ? `${changelog.trimEnd()}\n\n${marker}` : marker;
}

function readSparkleAppcast(appcastPath: string): string {
  if (!existsSync(appcastPath)) {
    throw new Error("缺少 Sparkle appcast: " + appcastPath);
  }
  const xml = readFileSync(appcastPath, "utf8");
  if (xml.includes("<!-- unsigned local appcast")) {
    throw new Error(`发布产物 ${appcastPath} 是未签名的本地占位 appcast，禁止发布`);
  }
  return xml;
}

/**
 * 从本机 generate_appcast 产物里抽出当前 build 的 EdDSA 签名
 * @param appcastPath 本地 appcast.xml
 * @param build CURRENT_PROJECT_VERSION
 */
export function readSparkleSignatures(
  appcastPath: string,
  build: string,
  version: string,
  zipName: string,
): SparkleSignatures {
  return parseSparkleSignatures(readSparkleAppcast(appcastPath), build, version, zipName);
}

function parseSparkleSignatures(
  xml: string,
  build: string,
  version: string,
  zipName: string,
): SparkleSignatures {
  const items = parseSparkleAppcast(xml, version, build);
  const matches = items.filter((item) =>
    item.buildVersion === build && item.shortVersion === version && item.mainFile.name === zipName,
  );
  const current = matches[0];
  const signature = current?.mainFile.sparkle?.edSignature;
  if (matches.length !== 1 || !signature?.trim()) {
    throw new Error(`appcast 缺少匹配 version=${version}, build=${build}, ZIP=${zipName} 的唯一签名主附件`);
  }
  return {
    zipSignature: signature,
    deltas: (current.deltaFiles ?? []).map((delta) => ({
      name: delta.name,
      edSignature: delta.sparkle?.edSignature,
      deltaFromVersion: delta.deltaFromVersion ?? delta.sparkle?.deltaFromVersion,
    })),
  };
}

/**
 * 把 ZIP / 说明 / delta 编成 QRls 附件列表，并带上 Sparkle 签名
 * @param files 本地产物
 * @param build 当前构建号
 */
export function collectSparkleAttachments(
  files: IQrlsPublishFiles,
  build: string,
  version: string,
): IFileInput[] {
  const signatures = readSparkleSignatures(files.appcastPath, build, version, basename(files.zipPath));
  return buildSparkleAttachments(files, signatures);
}

function buildSparkleAttachments(
  files: IQrlsPublishFiles,
  signatures: SparkleSignatures,
): IFileInput[] {
  const attachments: IFileInput[] = [
    {
      data: files.zipPath,
      name: basename(files.zipPath),
      edSignature: signatures.zipSignature,
    },
  ];
  if (existsSync(files.notesPath)) {
    attachments.push({
      data: files.notesPath,
      name: basename(files.notesPath),
    });
  }

  const signatureByName = new Map(
    signatures.deltas.map((delta) => [delta.name, delta]),
  );
  for (const deltaPath of files.deltaPaths) {
    const name = basename(deltaPath);
    const signed = signatureByName.get(name);
    attachments.push({
      data: deltaPath,
      name,
      edSignature: signed?.edSignature,
      deltaFromVersion: signed?.deltaFromVersion,
    });
  }
  return attachments;
}

function verifySparkleZip(zipPath: string, base64Signature: string, base64PublicKey: string): void {
  const publicKey = Buffer.from(base64PublicKey, "base64");
  if (publicKey.length !== 32 || publicKey.toString("base64") !== base64PublicKey) {
    throw new Error("SUPublicEDKey 不是有效的 Ed25519 公钥");
  }
  const signature = Buffer.from(base64Signature, "base64");
  if (signature.length !== 64 || signature.toString("base64") !== base64Signature) {
    throw new Error(`Sparkle ZIP 的 Ed25519 签名格式无效 (${zipPath})`);
  }

  // Ed25519 SubjectPublicKeyInfo header followed by the 32-byte Sparkle public key.
  const key = createPublicKey({
    key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), publicKey]),
    format: "der",
    type: "spki",
  });
  if (!verify(null, readFileSync(zipPath), key, signature)) {
    throw new Error(`Sparkle ZIP 的 Ed25519 签名校验失败 (${zipPath})`);
  }
}

/**
 * 调用 QRls：主发 R2，可选同步 GitHub
 * @param input 版本与本地产物
 */
export async function publishWithQrls(
  input: IQrlsPublishInput,
): Promise<IQRlsVersionResult> {
  if (!existsSync(input.dmgPath) || !existsSync(input.zipPath)) {
    throw new Error("QRls 发布缺少已公证的 DMG 或 Sparkle ZIP");
  }

  const appcast = readSparkleAppcast(input.appcastPath);
  const signatures = parseSparkleSignatures(appcast, input.build, input.version, basename(input.zipPath));
  if (input.sparklePublicKey !== undefined) {
    verifySparkleZip(input.zipPath, signatures.zipSignature, input.sparklePublicKey);
  }
  const attachments = buildSparkleAttachments(input, signatures);

  const minimum = validatePackagedApps(
    readZipAppInfo(input.zipPath, input.name),
    readDmgAppInfo(input.dmgPath, input.name),
    input.version,
  );
  const changelog = withMinimumMacOSMarker(
    input.changelog || (existsSync(input.notesPath) ? readFileSync(input.notesPath, "utf8") : ""),
    minimum,
  );

  const qrlsModule = await getQrlsModule();
  if (!qrlsModule?.qrls) {
    throw new Error("未找到 'qrls' 模块。如需发布到 R2，请先安装或链接 qrls。");
  }

  return qrlsModule.qrls({
    name: input.name,
    version: input.version,
    buildVersion: input.build,
    changelog,
    variants: {
      "macos-arm": {
        main: {
          data: input.dmgPath,
          name: basename(input.dmgPath),
        },
        files: attachments,
      },
    },
    sparkle: {
      enabled: true,
      origin: "r2",
      publishFeedTo: PUBLISH_GITHUB ? ["r2", "github"] : ["r2"],
      enclosure: "zip",
      mergeExisting: true,
      existingAppcast: appcast,
      maximumVersions: 10,
      title: `${input.name} Updates`,
      language: "zh-CN",
    },
    historyMax: 0,
    force: input.force === true,
    statePath: input.statePath,
    verbose: true,
    target: {
      r2: {
        onlineUrl: R2_ONLINE_URL,
        bucket: R2_BUCKET,
        path: R2_PATH,
      },
      ...(PUBLISH_GITHUB
        ? {
            github: {
              repo: input.repository,
            },
          }
        : {}),
    },
  });
}
