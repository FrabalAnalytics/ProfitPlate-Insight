type ReportError = { code?: string; message?: string };

// Give support a usable error code without exposing SQL, tenant data or internals.
export function menuReportError(error: ReportError): string {
 const code = /^[A-Z0-9]{5,12}$/.test(error.code ?? '') ? error.code : '';
 if (code === '22023') return error.message || 'Check the selected outlet, date and filters.';
 const reference = code ? ` Reference: ${code}.` : '';
 if (code === '57014') return 'Menu profitability took too long to calculate. Refresh once; if it repeats, share this reference with support.' + reference;
 if (code === '42501') return 'This account could not access the menu report. Ask your restaurant administrator to check its reporting permissions.' + reference;
 if (['PGRST202', 'PGRST203', '42883', '42703', '42P01'].includes(code ?? '')) return 'The menu reporting service could not run this report. Share this reference with support; no channel or menu reimport is needed.' + reference;
 return 'Menu profitability could not be loaded. Refresh once; if it repeats, share this message with support.' + reference;
}
