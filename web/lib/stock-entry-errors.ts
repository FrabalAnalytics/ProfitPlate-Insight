export function stockEntryError(error: {code?:string}, stage: 'production'|'inventory'|'setup'):string {
 const subject={production:'Production form',inventory:'Stock data',setup:'Processing setup'}[stage];
 const code=/^[A-Z0-9]{5,12}$/.test(error.code??'')?error.code:'';
 const reference=code?` Reference: ${code}.`:'';
 if(code==='42501')return `${subject} access was denied. Ask your administrator to check your centre permissions.${reference}`;
 if(code==='57014')return `${subject} took too long to load. Refresh once; if it repeats, share this message with support.${reference}`;
 return `${subject} could not be loaded. Refresh once; if it repeats, share this message with support.${reference}`;
}
