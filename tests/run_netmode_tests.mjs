// SPDX-License-Identifier: Apache-2.0

import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { resolve, join } from 'node:path';

if (!process.argv[2])
	throw new Error('Pass the web-interpreter/web directory containing ucode.js and ucode.wasm.');

const dir = resolve(process.argv[2]);
const require = createRequire(import.meta.url);
const compiler = require(join(dir, 'ucode.js'));
const vm = await compiler({ wasmBinary: readFileSync(join(dir, 'ucode.wasm')) });
const packageRoot = new URL('../luci-app-mtk-wed/root/usr/share/ucode/', import.meta.url);
const readTest = name => readFileSync(new URL(name, import.meta.url), 'utf8');
const readPkg = name => readFileSync(new URL(name, packageRoot), 'utf8');

function pointer(text) {
	const length = vm.lengthBytesUTF8(text);
	const ptr = vm._malloc(length + 1);
	vm.stringToUTF8(text, ptr, length + 1);
	return { ptr, length };
}

function put(path, source) {
	const name = pointer(path);
	const data = pointer(source);
	const result = vm._ucode_vfs_write(name.ptr, data.ptr, data.length);
	vm._free(name.ptr);
	vm._free(data.ptr);
	if (result !== 0)
		throw new Error('Could not install test file ' + path);
}

function run(path) {
	const name = pointer(path);
	vm._ucode_run_file(name.ptr);
	vm._free(name.ptr);
	const output = vm.UTF8ToString(vm._ucode_get_output());
	const error = vm.UTF8ToString(vm._ucode_get_error());
	if (output)
		process.stdout.write(output);
	if (error)
		throw new Error(error);
	vm._ucode_clear_output();
	vm._ucode_reset();
}

put('/mtk_netmode.uc', readPkg('mtk_netmode.uc'));
put('/topology.uc', readTest('test_netmode.uc').replace(/from '\.\.\/.*\/mtk_netmode\.uc'/, "from '/mtk_netmode.uc'"));
run('/topology.uc');

const driver = readPkg('mtk_netmode_rpc.uc')
	.replace(/^import .* from '(?:fs|ubus|uci)';\n/gm, '')
	.replace("'/usr/share/ucode/mtk_netmode.uc'", "'/mtk_netmode.uc'");
const cutoff = driver.indexOf("\ntry {\n\tprintf('%J\\n', main());");
if (cutoff < 0)
	throw new Error('Could not locate the RPC entry point for the platform fixture.');
put('/transaction.uc', readTest('netmode_rpc_fixture.uc') + '\n' + driver.slice(0, cutoff) +
	'\nrunMain = main;\ncurrentRevision = revision;\nrunRpcTests();\n');
run('/transaction.uc');
