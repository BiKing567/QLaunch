import { generateKeyPairSync, sign } from "node:crypto";
import { mkdtempSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, mock, test } from "bun:test";
import {
  collectSparkleAttachments,
  r2PublicUrl,
  readSparkleSignatures,
  publishWithQrls,
} from "./qrls-publish";

const sparkle2ElementAppcast = `<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <title>1.5.0</title>
      <sparkle:version>44</sparkle:version>
      <sparkle:shortVersionString>1.5.0</sparkle:shortVersionString>
      <enclosure url="https://download.qzrzz.com/qlaunch/QLaunch-1.5.0.zip" length="10" type="application/octet-stream" sparkle:edSignature="zip-sig-v2" />
      <sparkle:deltas>
        <enclosure url="https://download.qzrzz.com/qlaunch/QLaunch44-43.delta" length="4" type="application/octet-stream" sparkle:deltaFrom="43" sparkle:edSignature="delta-sig-v2" />
      </sparkle:deltas>
    </item>
  </channel>
</rss>
`;

const sampleAppcast = `<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <title>1.0.7</title>
      <enclosure url="https://download.qzrzz.com/qlaunch/QLaunch-1.0.7.zip" sparkle:version="11" sparkle:shortVersionString="1.0.7" length="10" type="application/octet-stream" sparkle:edSignature="zip-sig" />
      <sparkle:deltas>
        <enclosure url="https://download.qzrzz.com/qlaunch/QLaunch11-10.delta" sparkle:version="11" sparkle:shortVersionString="1.0.7" length="4" type="application/octet-stream" sparkle:deltaFrom="10" sparkle:edSignature="delta-sig" />
      </sparkle:deltas>
    </item>
  </channel>
</rss>
`;

test("r2PublicUrl 使用稳定公开前缀", () => {
  expect(r2PublicUrl("appcast.xml")).toBe(
    "https://download.qzrzz.com/qlaunch/appcast.xml",
  );
});

test("从 generate_appcast 产物读取当前 build 的 ZIP 与 delta 签名", () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-"));
  const appcastPath = join(dir, "appcast.xml");
  writeFileSync(appcastPath, sampleAppcast);
  const signatures = readSparkleSignatures(appcastPath, "11", "1.0.7", "QLaunch-1.0.7.zip");
  expect(signatures.zipSignature).toBe("zip-sig");
  expect(signatures.deltas).toEqual([
    {
      name: "QLaunch11-10.delta",
      edSignature: "delta-sig",
      deltaFromVersion: "10",
    },
  ]);
});

test("collectSparkleAttachments 把签名挂到 ZIP 和 delta 上", () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-"));
  const zipPath = join(dir, "QLaunch-1.0.7.zip");
  const notesPath = join(dir, "QLaunch-1.0.7.md");
  const deltaPath = join(dir, "QLaunch11-10.delta");
  const appcastPath = join(dir, "appcast.xml");
  writeFileSync(zipPath, "zip");
  writeFileSync(notesPath, "notes");
  writeFileSync(deltaPath, "delta");
  writeFileSync(appcastPath, sampleAppcast);

  const files = collectSparkleAttachments(
    {
      dmgPath: join(dir, "missing.dmg"),
      zipPath,
      notesPath,
      appcastPath,
      deltaPaths: [deltaPath],
    },
    "11",
    "1.0.7",
  );

  expect(files).toHaveLength(3);
  expect(files[0]).toMatchObject({
    name: "QLaunch-1.0.7.zip",
    edSignature: "zip-sig",
  });
  expect(files[2]).toMatchObject({
    name: "QLaunch11-10.delta",
    edSignature: "delta-sig",
    deltaFromVersion: "10",
  });
});

test("兼容 Sparkle 2 将版本号写在 item 子元素中的订阅格式", () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-v2-"));
  const appcastPath = join(dir, "appcast.xml");
  writeFileSync(appcastPath, sparkle2ElementAppcast);

  const signatures = readSparkleSignatures(appcastPath, "44", "1.5.0", "QLaunch-1.5.0.zip");
  expect(signatures.zipSignature).toBe("zip-sig-v2");
  expect(signatures.deltas).toEqual([
    {
      name: "QLaunch44-43.delta",
      edSignature: "delta-sig-v2",
      deltaFromVersion: "43",
    },
  ]);

});


test("拒绝版本与 build 分别来自不同 item 或仅一项匹配", () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-invalid-"));
  const appcastPath = join(dir, "appcast.xml");
  writeFileSync(appcastPath, sampleAppcast.replace("</channel>", sparkle2ElementAppcast.match(/<item>[\s\S]*?<\/item>/)![0] + "</channel>"));
  expect(() => readSparkleSignatures(appcastPath, "44", "1.0.7", "QLaunch-1.0.7.zip")).toThrow();
});

test("拒绝主 ZIP 无签名、只有 delta 签名或 ZIP 名称不匹配", () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-invalid-"));
  const appcastPath = join(dir, "appcast.xml");
  writeFileSync(appcastPath, sampleAppcast.replace('sparkle:edSignature="zip-sig"', ''));
  expect(() => readSparkleSignatures(appcastPath, "11", "1.0.7", "QLaunch-1.0.7.zip")).toThrow();
  writeFileSync(appcastPath, sampleAppcast);
  expect(() => readSparkleSignatures(appcastPath, "11", "1.0.7", "other.zip")).toThrow();
});


test("发布入口在调用发布器前拒绝无签名主 ZIP", async () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-publish-"));
  const dmgPath = join(dir, "QLaunch-1.0.7.dmg");
  const zipPath = join(dir, "QLaunch-1.0.7.zip");
  const appcastPath = join(dir, "appcast.xml");
  writeFileSync(dmgPath, "dmg");
  writeFileSync(zipPath, "zip");
  writeFileSync(appcastPath, sampleAppcast.replace('sparkle:edSignature="zip-sig"', ''));
  await expect(publishWithQrls({
    name: "QLaunch", version: "1.0.7", build: "11", repository: "test/test",
    dmgPath, zipPath, appcastPath, notesPath: join(dir, "missing.md"), deltaPaths: [],
  })).rejects.toThrow("唯一签名主附件");
});

test("补发仅在 ZIP 的字节与 Sparkle 签名匹配时调用发布器", async () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-verify-"));
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const sparklePublicKey = publicKey.export({ format: "jwk" }).x!;
  const original = Buffer.from("signed ZIP bytes");
  const replacement = Buffer.from("edited ZIP bytes");
  const signature = sign(null, original, privateKey).toString("base64");
  const appcast = sampleAppcast.replace("zip-sig", signature);
  const publish = mock(async (_options: unknown) => ({ version: "1.0.7" }));
  mock.module("qrls", () => ({ qrls: publish }));
  const input = {
    name: "QLaunch", version: "1.0.7", build: "11", repository: "test/test",
    dmgPath: join(dir, "QLaunch-1.0.7.dmg"),
    zipPath: join(dir, "QLaunch-1.0.7.zip"),
    appcastPath: join(dir, "appcast.xml"),
    notesPath: join(dir, "missing.md"),
    deltaPaths: [],
    sparklePublicKey: Buffer.from(sparklePublicKey, "base64url").toString("base64"),
  };
  try {
    writeFileSync(input.dmgPath, "dmg");
    writeFileSync(input.appcastPath, appcast);
    writeFileSync(input.zipPath, replacement);
    expect(statSync(input.zipPath).size).toBe(original.length);
    await expect(publishWithQrls(input)).rejects.toThrow("Ed25519 签名校验失败");
    expect(publish).not.toHaveBeenCalled();

    writeFileSync(input.zipPath, original);
    await expect(publishWithQrls(input)).resolves.toEqual({ version: "1.0.7" });
    expect(publish).toHaveBeenCalledTimes(1);
    expect(publish).toHaveBeenCalledWith(expect.objectContaining({
      variants: {
        "macos-arm": {
          main: { data: input.dmgPath, name: "QLaunch-1.0.7.dmg" },
          files: [{ data: input.zipPath, name: "QLaunch-1.0.7.zip", edSignature: signature }],
        },
      },
      sparkle: expect.objectContaining({ existingAppcast: appcast }),
    }));
  } finally {
    rmSync(dir, { recursive: true });
  }
});


test("忽略注释和 CDATA 中伪造的 item 与主附件", () => {
  const dir = mkdtempSync(join(tmpdir(), "qlaunch-qrls-xml-"));
  const appcastPath = join(dir, "appcast.xml");
  const fakeItem = sampleAppcast.match(/<item>[\s\S]*?<\/item>/)![0];
  const emptyFeed = sampleAppcast.replace(fakeItem, `<!-- ${fakeItem} -->`);
  writeFileSync(appcastPath, emptyFeed);
  expect(() => readSparkleSignatures(appcastPath, "11", "1.0.7", "QLaunch-1.0.7.zip")).toThrow();
  const fakeEnclosure = '<enclosure url="https://example.com/QLaunch-1.0.7.zip" sparkle:edSignature="fake" />';
  const unsigned = sampleAppcast.replace('sparkle:edSignature="zip-sig"', '');
  writeFileSync(appcastPath, unsigned.replace('<title>1.0.7</title>', `<description><![CDATA[${fakeEnclosure}]]></description>`));
  expect(() => readSparkleSignatures(appcastPath, "11", "1.0.7", "QLaunch-1.0.7.zip")).toThrow();
});
