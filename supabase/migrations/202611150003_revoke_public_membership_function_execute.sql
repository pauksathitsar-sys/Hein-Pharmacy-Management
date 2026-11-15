-- Membership helpers are SECURITY DEFINER and must not be callable by anon.
-- Authenticated clients retain EXECUTE because RLS policies and validated RPCs
-- use these helpers after auth.uid() has been established.
revoke all on function public.create_pharmacy_for_current_user(text, uuid, text, text) from public, anon;
grant execute on function public.create_pharmacy_for_current_user(text, uuid, text, text) to authenticated;
revoke all on function public.is_pharmacy_member(uuid) from public, anon;
revoke all on function public.is_pharmacy_owner(uuid) from public, anon;
grant execute on function public.is_pharmacy_member(uuid) to authenticated;
grant execute on function public.is_pharmacy_owner(uuid) to authenticated;
