import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import ts from 'typescript';
const js=ts.transpileModule(await readFile(new URL('../lib/menu-report-errors.ts',import.meta.url),'utf8'),{compilerOptions:{module:ts.ModuleKind.ESNext}}).outputText;
const {menuReportError}=await import('data:text/javascript;base64,'+Buffer.from(js).toString('base64'));
test('timeout and permission failures have distinct actions and stable support references',()=>{
 assert.match(menuReportError({code:'57014'}),/too long.*57014/);
 assert.match(menuReportError({code:'42501'}),/permissions.*42501/);
});
test('backend failures expose the code without leaking database messages',()=>{
 for(const code of ['PGRST202','PGRST203','42883','42703','42P01','XX000']){
  const result=menuReportError({code,message:'private SQL, prices and customer data'});
  assert.ok(result.includes(code));assert.ok(!result.includes('private SQL'));
 }
 assert.ok(!menuReportError({code:'untrusted <value>',message:'secret'}).includes('untrusted'));
});
test('input validation remains actionable and a transport failure has no invented reference',()=>{
 assert.equal(menuReportError({code:'22023',message:'Choose an active outlet.'}),'Choose an active outlet.');
 assert.ok(!menuReportError({message:'Network failure'}).includes('Reference:'));
});
