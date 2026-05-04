import re

with open('src/pages/Purchasing.jsx', 'r', encoding='utf-8') as f:
    text = f.read()

old_pattern = re.compile(r'  function printPurchaseA4\(po\) \{.*?\bsetTimeout\b.*?\n  \}', re.DOTALL)

new_func = r"""  async function printPurchaseA4(po) {
    if (!po) return

    const esc = (v) => String(v ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;')

    const rows = (po.purchase_order_items || []).map((item, idx) => `
      <tr>
        <td>${idx + 1}</td>
        <td>${esc(item.products?.name || '')} ${esc(item.sale_unit)}</td>
        <td class="right">${esc(item.qty_ordered)}</td>
        <td class="right">₹${esc(fmt(item.unit_cost))}</td>
        <td class="right">₹${esc(fmt(item.line_total))}</td>
      </tr>
    `).join('')

    const html = `
<style>
*{margin:0;padding:0;box-sizing:border-box;}
body{
  font-family:'Segoe UI',Tahoma,Geneva,Verdana,sans-serif;
  color:#1a1a1a;
  background:#f3f4f6;
  padding:28px;
}
.page{
  background:#fff;
  max-width:760px;
  margin:0 auto;
  padding:32px 36px 28px;
  box-shadow:0 4px 28px rgba(0,0,0,.13);
}
.header{
  display:flex;
  justify-content:space-between;
  align-items:flex-end;
  border-bottom:2px solid #1a1a1a;
  padding-bottom:12px;
  margin-bottom:24px;
}
.title{font-size:26px;font-weight:800;letter-spacing:-0.5px;}
.sub-title{font-size:14px;color:#555;}
.meta-box{
  display:grid;
  grid-template-columns:1fr 1fr;
  gap:24px;
  margin-bottom:24px;
  font-size:13px;
}
.meta-box strong{font-weight:700;}
.table{width:100%;border-collapse:collapse;margin-bottom:24px;font-size:13px;}
.table th{text-align:left;border-bottom:1px solid #1a1a1a;padding:8px 4px;font-weight:700;}
.table td{border-bottom:1px solid #dee2e6;padding:8px 4px;}
.table th.right,.table td.right{text-align:right;}
.table th.center,.table td.center{text-align:center;}
.totals{width:280px;float:right;font-size:14px;}
.totals .row{display:flex;justify-content:space-between;padding:4px 0;}
.totals .row.grand{border-top:2px solid #1a1a1a;font-weight:800;font-size:18px;margin-top:6px;padding-top:8px;}
.footer{clear:both;text-align:center;font-size:12px;color:#888;margin-top:48px;border-top:1px solid #dee2e6;padding-top:16px;}
</style>
<div class="page">
  <div class="header">
    <div>
      <div class="title">PURCHASE ORDER</div>
      <div class="sub-title">TRT General Store</div>
    </div>
    <div style="text-align:right;">
      <div style="font-weight:700;font-size:18px;">PO #: ${esc(po.po_number)}</div>
      <div style="font-size:13px;color:#555;margin-top:4px;">Date: ${esc(po.order_date || '-')}</div>
    </div>
  </div>

  <div class="meta-box">
    <div>
      <div style="font-weight:800;margin-bottom:4px;">To (Supplier):</div>
      <div style="font-size:15px;font-weight:600;">${esc(po.suppliers?.name || 'Walk-in')}</div>
      <div>${esc(po.suppliers?.contact_info || '')}</div>
      <div>GSTIN: ${esc(po.suppliers?.gstin || 'N/A')}</div>
    </div>
    <div>
      <div style="font-weight:800;margin-bottom:4px;">Delivery Location:</div>
      <div style="font-weight:600;">TRT General Store</div>
      <div>Main Warehouse</div>
      <div>Contact: +91 xxxxxxxxxx</div>
    </div>
  </div>

  <table class="table">
    <thead>
      <tr>
        <th width="5%">#</th>
        <th width="45%">Item Description</th>
        <th width="15%" class="right">Qty</th>
        <th width="15%" class="right">Rate</th>
        <th width="20%" class="right">Total</th>
      </tr>
    </thead>
    <tbody id="po-items">
      ${rows}
    </tbody>
  </table>

  <div class="totals">
    <div class="row">
      <span>Subtotal</span>
      <span>₹${esc(fmt(po.total_amount || 0))}</span>
    </div>
    <div class="row grand">
      <span>Total Amount</span>
      <span>₹${esc(fmt(po.total_amount || 0))}</span>
    </div>
  </div>

  <div style="clear:both; padding-top:48px;">
    <div style="font-weight:600;margin-bottom:8px;">Terms & Conditions:</div>
    <ul style="font-size:12px;color:#444;padding-left:20px;line-height:1.6;">
      <li>Please reference the PO number on all invoices and shipping documents.</li>
      <li>All items must meet agreed quality standards. Damaged goods will be rejected.</li>
      <li>Delivery expected within agreed timeframe.</li>
    </ul>
  </div>

  <div style="margin-top:60px; display:flex; justify-content:space-between; width:100%;">
    <div style="text-align:center; width:200px;">
      <div style="border-bottom:1px solid #1a1a1a; margin-bottom:8px; height:40px;"></div>
      <div style="font-size:12px; font-weight:600;">Authorized Signatory</div>
      <div style="font-size:11px; color:#555;">TRT General Store</div>
    </div>
    <div style="text-align:center; width:200px;">
      <div style="border-bottom:1px solid #1a1a1a; margin-bottom:8px; height:40px;"></div>
      <div style="font-size:12px; font-weight:600;">Supplier Acceptance</div>
      <div style="font-size:11px; color:#555;">Sign & Stamp</div>
    </div>
  </div>

  <div class="footer">
    Generated by TRT ShopOS &bull; ${esc(new Date().toLocaleString())}
  </div>
</div>`

    await printInkjet(html)
  }"""

new_text = old_pattern.sub(new_func, text)

# Handle the case where the regex might fail to prevent wiping file
if new_text != text:
    with open('src/pages/Purchasing.jsx', 'w', encoding='utf-8') as f:
        f.write(new_text)
    print("Replaced string block successfully!")
else:
    print("Regex matched nothing in the file!")
