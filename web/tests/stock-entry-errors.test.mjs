import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import ts from 'typescript';
const js=ts.transpileModule(await readFile(new URL('../lib/stock-entry-errors.ts',import.meta.url),'utf8'),{compilerOptions:{module:ts.ModuleKind.ESNext}}).outputText;
const {stockEntryError}=await import('data:text/javascript;base64,'+Buffer.from(js).toString('base64'));
test('stock entry distinguishes timeout, denied access and loading failure without disclosing database details',()=>{
 assert.match(stockEntryError({code:'57014'},'production'),/Production form took too long.*57014/);
 assert.match(stockEntryError({code:'42501'},'setup'),/Processing setup access was denied.*42501/);
 assert.match(stockEntryError({code:'PGRST202'},'production'),/could not be loaded.*PGRST202/);
 assert.ok(!stockEntryError({code:'<private>'},'inventory').includes('<private>'));
 assert.ok(!stockEntryError({},'production').includes('permissions'));
});
