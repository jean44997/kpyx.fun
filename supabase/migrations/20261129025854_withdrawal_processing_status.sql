-- New withdrawal requests enter the manual processing queue immediately.
create or replace function public.kpyx_request_withdrawal(p_user_id uuid,p_amount_xof bigint,p_method text,p_destination text)
returns uuid language plpgsql security definer set search_path=''
as $$
declare uid uuid:=p_user_id; fee bigint; rid uuid:=gen_random_uuid(); balance bigint; txid uuid;
begin
 if uid is null then raise exception 'authentication_required'; end if;
 if p_amount_xof<1200 or mod(p_amount_xof,100)<>0 then raise exception 'invalid_amount'; end if;
 if p_method not in ('wave','orange','mtn','moov','djamo') or length(trim(p_destination))<6 or length(p_destination)>80 then raise exception 'invalid_destination'; end if;
 perform public.kpyx_settle_matured_vips(uid);
 if exists(select 1 from public.withdrawal_requests where user_id=uid and status in ('pending','processing')) then raise exception 'withdrawal_already_pending'; end if;
 fee:=round(p_amount_xof*0.07);
 select balance_xof into balance from public.wallets where user_id=uid for update;
 if balance is null or balance<p_amount_xof then raise exception 'insufficient_balance'; end if;
 update public.wallets set balance_xof=balance_xof-p_amount_xof,updated_at=now() where user_id=uid;
 insert into public.withdrawal_requests(id,user_id,amount_xof,fee_xof,net_xof,payment_method,destination,status)
   values(rid,uid,p_amount_xof,fee,p_amount_xof-fee,p_method,trim(p_destination),'processing');
 insert into public.wallet_transactions(user_id,kind,direction,amount_xof,status,description)
   values(uid,'withdrawal','debit',p_amount_xof,'pending','Demande de retrait en cours de traitement') returning id into txid;
 update public.withdrawal_requests set wallet_transaction_id=txid where id=rid;
 insert into public.notifications(user_id,title,body,kind)
   values(uid,'Retrait en cours de traitement','Votre retrait est en cours de traitement manuel. Frais : '||fee::text||' FCFA.','withdrawal');
 return rid;
end $$;
revoke all on function public.kpyx_request_withdrawal(uuid,bigint,text,text) from public,anon,authenticated;
grant execute on function public.kpyx_request_withdrawal(uuid,bigint,text,text) to service_role;

-- Keep manually managed requests resolvable, including preexisting pending rows.
create or replace function public.kpyx_resolve_withdrawal(p_request_id uuid,p_status text)
returns boolean language plpgsql security definer set search_path=''
as $$
declare request public.withdrawal_requests%rowtype;
begin
 if p_status not in ('paid','rejected') then raise exception 'invalid_withdrawal_status'; end if;
 select * into request from public.withdrawal_requests where id=p_request_id for update;
 if not found or request.status not in ('pending','processing') then return false; end if;
 update public.withdrawal_requests set status=p_status,updated_at=now() where id=request.id;
 if p_status='rejected' then
   update public.wallets set balance_xof=balance_xof+request.amount_xof,updated_at=now() where user_id=request.user_id;
   update public.wallet_transactions set status='reversed' where id=request.wallet_transaction_id and status='pending';
   insert into public.wallet_transactions(user_id,kind,direction,amount_xof,status,description)
     values(request.user_id,'refund','credit',request.amount_xof,'confirmed','Remboursement du retrait refusé');
   insert into public.notifications(user_id,title,body,kind)
     values(request.user_id,'Retrait refusé','Le montant réservé a été recrédité sur votre portefeuille.','withdrawal');
 else
   insert into public.notifications(user_id,title,body,kind)
     values(request.user_id,'Retrait effectué','Votre retrait manuel de '||request.net_xof::text||' FCFA a été traité.','withdrawal');
 end if;
 return true;
end $$;
revoke all on function public.kpyx_resolve_withdrawal(uuid,text) from public,anon,authenticated;
grant execute on function public.kpyx_resolve_withdrawal(uuid,text) to service_role;
