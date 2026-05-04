const fs = require('fs');

let code = fs.readFileSync('src/pages/Purchasing.jsx', 'utf-8');

// Replace the literal \` with `
code = code.replace(/\\`/g, '`');

// Replace the literal \$ with $
code = code.replace(/\\\$/g, '$');

fs.writeFileSync('src/pages/Purchasing.jsx', code, 'utf-8');
console.log("Fixed backticks and dollar signs!");
