// signrelease 只在持钥人的离线机器读取现有私钥；不生成或导出密钥，不联网。
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"

	"github.com/fz51/ReleaseDeck/tools/winupdate/internal/releaseformat"
)

const usage = `用法：
  signrelease sign --archive <ReleaseDeck-windows-x64.zip> --tag <发行标签> --private-key <PKCS8-PEM文件> --public-key <Base64公钥>
  signrelease verify --archive <ReleaseDeck-windows-x64.zip> --tag <发行标签> --public-key <Base64公钥> [--signature <签名文件>]

sign 在 ZIP 同目录排他创建 ReleaseDeck-windows-x64.zip.sig（原始64字节），不会覆盖。
公钥必须是标准Base64编码的原始32字节 Ed25519 公钥。私钥只支持单个未加密 PKCS8 PRIVATE KEY PEM。
工具不生成测试或正式密钥；一次性CI密钥应由测试流程在其临时目录另行生成。
`

type options struct{ command, archive, tag, public, private, signature string }

type localInput struct {
	root                *os.Root
	file                *os.File
	name, parent        string
	initial, parentInfo os.FileInfo
}

func plainInfo(info os.FileInfo, directory bool) bool {
	if info == nil || directory && info.Mode().Type() != os.ModeDir || !directory && !info.Mode().IsRegular() {
		return false
	}
	// 某些 Windows 重解析标签不带 ModeSymlink；也检查原始属性位。
	value := reflect.ValueOf(info.Sys())
	if value.Kind() == reflect.Pointer && !value.IsNil() {
		value = value.Elem()
	}
	if value.Kind() == reflect.Struct {
		field := value.FieldByName("FileAttributes")
		if field.IsValid() {
			if field.Kind() != reflect.Uint32 && field.Kind() != reflect.Uint {
				return false
			}
			return field.Uint()&0x400 == 0
		}
	}
	return true
}

func openLocal(path string, limit int64, expectedName string) (*localInput, error) {
	if path == "" {
		return nil, errors.New("文件路径为空")
	}
	for _, part := range strings.Split(filepath.ToSlash(path), "/") {
		if part == ".." {
			return nil, errors.New("文件路径不能含父目录跳转")
		}
	}
	if volume := filepath.VolumeName(path); volume != "" && !filepath.IsAbs(path) {
		return nil, errors.New("不支持驱动器相对路径")
	}
	absolute, err := filepath.Abs(path)
	if err != nil || strings.HasPrefix(absolute, `\\`) {
		return nil, errors.New("只接受本地普通文件路径")
	}
	name := filepath.Base(absolute)
	if expectedName != "" && name != expectedName {
		return nil, errors.New("文件名必须为 " + expectedName)
	}
	if strings.ContainsAny(name, `:<>"|?*`) || strings.HasSuffix(name, ".") || strings.HasSuffix(name, " ") {
		return nil, errors.New("文件名不安全")
	}
	parent := filepath.Dir(absolute)
	for current := parent; ; current = filepath.Dir(current) {
		info, err := os.Lstat(current)
		if err != nil || !plainInfo(info, true) {
			return nil, errors.New("文件父目录不可读取或经过链接、重解析点")
		}
		if filepath.Dir(current) == current {
			break
		}
	}
	parentInfo, err := os.Lstat(parent)
	if err != nil {
		return nil, errors.New("无法读取文件目录")
	}
	root, err := os.OpenRoot(parent)
	if err != nil {
		return nil, errors.New("无法打开文件目录")
	}
	ok := false
	defer func() {
		if !ok {
			root.Close()
		}
	}()
	rootInfo, err := root.Stat(".")
	if err != nil || !os.SameFile(parentInfo, rootInfo) {
		return nil, errors.New("文件目录发生变化")
	}
	before, err := root.Lstat(name)
	if err != nil || !plainInfo(before, false) || before.Size() < 1 || before.Size() > limit {
		return nil, errors.New("文件不是允许大小的本地普通文件")
	}
	file, err := root.Open(name)
	if err != nil {
		return nil, errors.New("无法打开文件")
	}
	opened, err := file.Stat()
	if err != nil || !plainInfo(opened, false) || !os.SameFile(before, opened) {
		file.Close()
		return nil, errors.New("文件在打开时发生变化")
	}
	input := &localInput{root: root, file: file, name: name, parent: parent, initial: before, parentInfo: parentInfo}
	if !input.unchanged() {
		file.Close()
		return nil, errors.New("文件或目录在打开时发生变化")
	}
	ok = true
	return input, nil
}

func (input *localInput) close() { input.file.Close(); input.root.Close() }
func (input *localInput) unchanged() bool {
	parent, err := os.Lstat(input.parent)
	if err != nil || !plainInfo(parent, true) || !os.SameFile(parent, input.parentInfo) {
		return false
	}
	path, err := input.root.Lstat(input.name)
	if err != nil || !plainInfo(path, false) || !os.SameFile(path, input.initial) {
		return false
	}
	opened, err := input.file.Stat()
	return err == nil && plainInfo(opened, false) && opened.Size() == input.initial.Size() && opened.ModTime().Equal(input.initial.ModTime()) && path.Size() == opened.Size() && path.ModTime().Equal(opened.ModTime())
}

func publicKey(value string) (ed25519.PublicKey, error) {
	if len(value) != 44 {
		return nil, errors.New("公钥需要标准Base64编码的32字节 Ed25519 公钥")
	}
	decoded, err := base64.StdEncoding.Strict().DecodeString(value)
	if err != nil || len(decoded) != ed25519.PublicKeySize || base64.StdEncoding.EncodeToString(decoded) != value || bytes.Equal(decoded, make([]byte, 32)) {
		return nil, errors.New("公钥格式无效")
	}
	return ed25519.PublicKey(decoded), nil
}

func readPrivateKey(path string, public ed25519.PublicKey) (ed25519.PrivateKey, error) {
	input, err := openLocal(path, 16<<10, "")
	if err != nil {
		return nil, errors.New("无法安全读取私钥文件：需要本地普通 PKCS8 PEM 文件")
	}
	defer input.close()
	raw, err := io.ReadAll(io.LimitReader(input.file, (16<<10)+1))
	defer clear(raw)
	if err != nil || int64(len(raw)) != input.initial.Size() || !input.unchanged() {
		return nil, errors.New("私钥文件读取不完整或发生变化")
	}
	trimmed := bytes.TrimSpace(raw)
	if !bytes.HasPrefix(trimmed, []byte("-----BEGIN PRIVATE KEY-----")) {
		return nil, errors.New("私钥只支持单个未加密 PKCS8 PRIVATE KEY PEM")
	}
	block, rest := pem.Decode(trimmed)
	if block == nil {
		return nil, errors.New("私钥 PEM 格式无效")
	}
	defer clear(block.Bytes)
	if block.Type != "PRIVATE KEY" || len(block.Headers) != 0 || len(bytes.TrimSpace(rest)) != 0 {
		return nil, errors.New("私钥只支持单个未加密 PKCS8 PRIVATE KEY PEM")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("私钥 PKCS8 格式无效")
	}
	private, ok := parsed.(ed25519.PrivateKey)
	if !ok || len(private) != ed25519.PrivateKeySize {
		return nil, errors.New("私钥必须为 Ed25519")
	}
	if !bytes.Equal(private.Public().(ed25519.PublicKey), public) {
		clear(private)
		return nil, errors.New("指定公钥与私钥不匹配，未生成签名")
	}
	return private, nil
}

func digestArchive(input *localInput) (int64, [32]byte, error) {
	var digest [32]byte
	if _, err := input.file.Seek(0, io.SeekStart); err != nil {
		return 0, digest, errors.New("无法读取压缩包")
	}
	hash := sha256.New()
	count, err := io.Copy(hash, io.LimitReader(input.file, releaseformat.MaxPackageBytes+1))
	if err != nil || count != input.initial.Size() || count > releaseformat.MaxPackageBytes || !input.unchanged() {
		return 0, digest, errors.New("压缩包读取不完整或发生变化")
	}
	copy(digest[:], hash.Sum(nil))
	return count, digest, nil
}

func sign(opts options, public ed25519.PublicKey) (int64, [32]byte, error) {
	var empty [32]byte
	private, err := readPrivateKey(opts.private, public)
	if err != nil {
		return 0, empty, err
	}
	defer clear(private)
	archive, err := openLocal(opts.archive, releaseformat.MaxPackageBytes, releaseformat.ArchiveName)
	if err != nil {
		return 0, empty, err
	}
	defer archive.close()
	size, digest, err := digestArchive(archive)
	if err != nil {
		return 0, empty, err
	}
	signature := ed25519.Sign(private, releaseformat.Payload(opts.tag, size, digest))
	if !ed25519.Verify(public, releaseformat.Payload(opts.tag, size, digest), signature) {
		return 0, empty, errors.New("签名自检失败")
	}
	output, err := archive.root.OpenFile(releaseformat.SignatureName, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, empty, errors.New("无法排他创建签名文件；已存在时不会覆盖")
	}
	complete := false
	defer func() {
		if !complete {
			archive.root.Remove(releaseformat.SignatureName)
		}
	}()
	n, writeErr := output.Write(signature)
	if writeErr == nil && n != ed25519.SignatureSize {
		writeErr = io.ErrShortWrite
	}
	if writeErr == nil {
		writeErr = output.Sync()
	}
	closeErr := output.Close()
	if writeErr != nil || closeErr != nil {
		return 0, empty, errors.New("无法完整保存签名文件")
	}
	// 输出前再读一次压缩包，避免在长时间签名操作期间发布变化后的包。
	sizeAgain, digestAgain, err := digestArchive(archive)
	if err != nil || sizeAgain != size || digestAgain != digest {
		return 0, empty, errors.New("签名过程中压缩包发生变化，已移除签名")
	}
	complete = true
	return size, digest, nil
}

func verify(opts options, public ed25519.PublicKey) (int64, [32]byte, error) {
	var empty [32]byte
	archive, err := openLocal(opts.archive, releaseformat.MaxPackageBytes, releaseformat.ArchiveName)
	if err != nil {
		return 0, empty, err
	}
	defer archive.close()
	sigPath := opts.signature
	if sigPath == "" {
		sigPath = filepath.Join(archive.parent, releaseformat.SignatureName)
	}
	sig, err := openLocal(sigPath, ed25519.SignatureSize, releaseformat.SignatureName)
	if err != nil {
		return 0, empty, errors.New("无法安全读取原始64字节签名文件")
	}
	defer sig.close()
	raw, err := io.ReadAll(io.LimitReader(sig.file, ed25519.SignatureSize+1))
	if err != nil || len(raw) != ed25519.SignatureSize || !sig.unchanged() {
		return 0, empty, errors.New("签名文件必须为原始64字节且读取期间保持不变")
	}
	size, digest, err := digestArchive(archive)
	if err != nil {
		return 0, empty, err
	}
	if !ed25519.Verify(public, releaseformat.Payload(opts.tag, size, digest), raw) {
		return 0, empty, errors.New("签名与压缩包、公钥或目标版本不匹配")
	}
	return size, digest, nil
}

func run(args []string, out, diagnostics io.Writer) int {
	if len(args) == 0 || args[0] == "--help" || args[0] == "-h" {
		fmt.Fprint(out, usage)
		if len(args) == 0 {
			return 2
		}
		return 0
	}
	opts := options{command: args[0]}
	if opts.command != "sign" && opts.command != "verify" {
		fmt.Fprintln(diagnostics, "未知命令；请运行 signrelease --help。")
		return 2
	}
	flags := flag.NewFlagSet("signrelease "+opts.command, flag.ContinueOnError)
	// 参数错误也不回显调用方输入，防止误把敏感文本粘贴为参数后进入日志。
	flags.SetOutput(io.Discard)
	flags.StringVar(&opts.archive, "archive", "", "本地Windows ZIP")
	flags.StringVar(&opts.tag, "tag", "", "发行标签原文")
	flags.StringVar(&opts.public, "public-key", "", "原始32字节公钥的标准Base64")
	if opts.command == "sign" {
		flags.StringVar(&opts.private, "private-key", "", "现有PKCS8 PEM私钥路径")
	} else {
		flags.StringVar(&opts.signature, "signature", "", "原始64字节签名文件")
	}
	if err := flags.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprint(out, usage)
			return 0
		}
		fmt.Fprintln(diagnostics, "参数无效；请运行 signrelease --help。")
		return 2
	}
	if flags.NArg() != 0 || opts.archive == "" || opts.public == "" || !releaseformat.ValidTag(opts.tag) || opts.command == "sign" && opts.private == "" {
		fmt.Fprintln(diagnostics, "缺少必需参数或发行标签格式无效；请运行 signrelease --help。")
		return 2
	}
	public, err := publicKey(opts.public)
	if err != nil {
		fmt.Fprintln(diagnostics, err)
		return 1
	}
	var size int64
	var digest [32]byte
	if opts.command == "sign" {
		size, digest, err = sign(opts, public)
	} else {
		size, digest, err = verify(opts, public)
	}
	if err != nil {
		fmt.Fprintln(diagnostics, err)
		return 1
	}
	label := "签名有效"
	if opts.command == "sign" {
		label = "已创建并自检原始64字节签名 " + releaseformat.SignatureName
	}
	fmt.Fprintf(out, "%s\n版本 %s\n字节数 %d\nSHA-256 %x\n", label, opts.tag, size, digest)
	return 0
}

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }
