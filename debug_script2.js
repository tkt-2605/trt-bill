const fs = require('fs');

const file1 = 'c:/Users/user/Downloads/trtshop-v3.3-fixed/SETUP_OFFICIAL.sql';

let content = fs.readFileSync(file1, 'utf8');
const searchStr = 'CREATE OR REPLACE FUNCTION "public"."get_customer_eligible_spend"';
const idx = content.indexOf(searchStr);

console.log('Index of get_customer_eligible_spend:', idx);
if (idx !== -1) {
    const endIdx = content.indexOf('$$;', idx);
    console.log('End index:', endIdx);
    const oldFunc = content.substring(idx, endIdx + 3);
    
    const newFunc = `CREATE OR REPLACE FUNCTION "public"."get_customer_eligible_spend"("p_customer_id" bigint) RETURNS numeric
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_spent numeric;
BEGIN
  SELECT COALESCE(SUM(bi.line_total - COALESCE(bri_agg.tot_refund, 0)), 0)
  INTO v_spent
  FROM public.bills b
  JOIN public.bill_items bi ON bi.bill_id = b.id
  JOIN public.products p ON p.id = bi.product_id
  LEFT JOIN (
    SELECT bill_item_id, SUM(refund_amount) as tot_refund
    FROM public.bill_return_items
    GROUP BY bill_item_id
  ) bri_agg ON bri_agg.bill_item_id = bi.id
  WHERE b.customer_id = p_customer_id
    AND b.status = 'paid'
    AND b.bill_date >= date_trunc('month', CURRENT_DATE)
    AND NOT p.discount_ineligible;
    
  RETURN v_spent;
END;
$$;`;
    
    content = content.replace(oldFunc, newFunc);
    fs.writeFileSync(file1, content);
    console.log('Successfully replaced get_customer_eligible_spend in SETUP_OFFICIAL.sql');
}
