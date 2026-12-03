*&---------------------------------------------------------------------*
*&ZAG_PARALL_JOB_INCL- Esecuzione a chunk tramite job in background
*&
*& Autonomo: dichiara la propria selection screen. Un job per chunk: il
*& template rilancia il report stesso (xv_program) con p_ckey = chiave
*& del cluster INDX del chunk. I dati passano da INDX (aree ZI / ZO);
*& l'esito dei job si legge da TBTCO.
*& Param: p_jnjob = max job contemporanei, p_jrec = righe per chunk
*&
*& Nel report, a inizio START-OF-SELECTION:
*&   IF p_ckey IS NOT INITIAL.
*&     PERFORM elab_chunk USING p_ckey.
*&     RETURN.
*&   ENDIF.
*& Senza questo ramo il job rieseguirebbe l'intero report.
*&
*& Uso: PERFORM schedule_job_bg USING gt_master sy-repid 'ELAB_CHUNK'
*&        CHANGING gt_result.   (xv_form non usato: il job chiama elab_chunk)
*&
*&   FORM elab_chunk USING xv_key TYPE indx_srtfd.
*&     DATA: lt_chunk  TYPE tt_row,
*&           lt_params TYPE STANDARD TABLE OF rsparams,
*&           ls_indx   TYPE indx.
*&
*&     IMPORT chunk = lt_chunk params = lt_params
*&       FROM DATABASE indx(zi) TO ls_indx ID xv_key.
*&
*&     PERFORM zbp_set_selscreen USING lt_params.
*&
*&     LOOP AT lt_chunk ASSIGNING FIELD-SYMBOL(<ls_row>).
*&       PERFORM elab_row CHANGING <ls_row>.
*&     ENDLOOP.
*&
*&     EXPORT result = lt_chunk
*&       TO DATABASE indx(zo) FROM ls_indx ID xv_key.
*&
*&   ENDFORM.
*&---------------------------------------------------------------------*

TYPES: BEGIN OF ty_job_reg,
         jobname  TYPE tbtcjob-jobname,
         jobcount TYPE tbtcjob-jobcount,
         key      TYPE indx_srtfd,         " chiave del cluster INDX di questo chunk
         status   TYPE c LENGTH 1,         " L=lanciato, O=ok, E=errore
         msg      TYPE char255,
       END OF ty_job_reg.

DATA: gv_active_jobs TYPE i,               " job lanciati e non ancora terminati
      gt_job_reg     TYPE HASHED TABLE OF ty_job_reg WITH UNIQUE KEY jobname,
      gr_job_result  TYPE REF TO data.     " puntatore al result

SELECTION-SCREEN BEGIN OF BLOCK zj1 WITH FRAME.
PARAMETERS: p_jnjob TYPE i DEFAULT 10 OBLIGATORY,
            p_jrec  TYPE i DEFAULT 100 OBLIGATORY.
SELECTION-SCREEN END OF BLOCK zj1.

PARAMETERS p_ckey TYPE indx_srtfd NO-DISPLAY.

*&---------------------------------------------------------------------*
*& Spezza la master in chunk, ne scrive uno alla volta nel cluster INDX
*& e lancia un job per chunk (max p_jnjob attivi). Torna quando tutti i
*& job sono terminati; i risultati arrivano in yt_result.
*&---------------------------------------------------------------------*
FORM schedule_job_bg USING    xt_master_data TYPE STANDARD TABLE
                              xv_program     TYPE syrepid
                              xv_form        TYPE char30
                     CHANGING yt_result      TYPE STANDARD TABLE.

  DATA: lr_chunk      TYPE REF TO data,
        ls_indx       TYPE indx,
        lv_key        TYPE indx_srtfd,
        lv_cnt        TYPE i,
        lv_from       TYPE i VALUE 1,
        lv_to         TYPE i,
        lv_total      TYPE i,
        lv_chunks     TYPE i,
        lv_job        TYPE tbtcjob-jobname,
        lv_jobcnt     TYPE tbtcjob-jobcount,
        lv_ok         TYPE abap_bool,
        lv_msg        TYPE char255,
        lt_params     TYPE STANDARD TABLE OF rsparams,
        lt_job_params TYPE STANDARD TABLE OF rsparams.

  FIELD-SYMBOLS <lt_chunk> TYPE STANDARD TABLE.

  CLEAR: yt_result, gt_job_reg, gv_active_jobs.
  GET REFERENCE OF yt_result INTO gr_job_result.

  CREATE DATA lr_chunk LIKE xt_master_data.
  ASSIGN lr_chunk->* TO <lt_chunk>.

  lv_total  = lines( xt_master_data ).
  lv_chunks = ( lv_total + p_jrec - 1 ) DIV p_jrec.

  " Selection screen del report: viaggia nel cluster e nel SUBMIT
  CALL FUNCTION 'RS_REFRESH_FROM_SELECTOPTIONS'
    EXPORTING
      curr_report     = xv_program
    TABLES
      selection_table = lt_params
    EXCEPTIONS
      OTHERS          = 1.

  " p_ckey non deve viaggiare nel cluster: zbp_set_selscreen lo azzererebbe
  DELETE lt_params WHERE selname = 'P_CKEY'.

  WHILE lv_from <= lv_total.
    lv_to = nmin(
              val1 = lv_from + p_jrec - 1
              val2 = lv_total
            ).

    CLEAR <lt_chunk>.
    APPEND LINES OF xt_master_data FROM lv_from TO lv_to TO <lt_chunk>.

    lv_key  = cl_system_uuid=>create_uuid_c22_static( ).
    ls_indx = VALUE #(
                aedat = sy-datum
                usera = sy-uname
                pgmid = xv_program
              ).

    EXPORT chunk  = <lt_chunk>
           params = lt_params
      TO DATABASE indx(zi) FROM ls_indx ID lv_key.
    CALL FUNCTION 'DB_COMMIT'.

    " Aspetta che si liberi uno slot (max p_jnjob job attivi)
    PERFORM zbp_poll_jobs.
    WHILE gv_active_jobs >= p_jnjob.
      WAIT UP TO 5 SECONDS.
      PERFORM zbp_poll_jobs.
      PERFORM zbp_show_job_progress USING lv_chunks lv_cnt.
    ENDWHILE.

    lv_cnt = lv_cnt + 1.
    lv_job = |ZBP_PARALL_{ lv_cnt WIDTH = 6 ALIGN = RIGHT PAD = '0' }|.

    " Selection screen del job = quella del report + p_ckey del chunk
    lt_job_params = lt_params.
    DELETE lt_job_params WHERE selname = 'P_CKEY'.
    APPEND VALUE #( selname = 'P_CKEY' kind = 'P' sign = 'I' option = 'EQ' low = lv_key )
      TO lt_job_params.

    " Lancio: JOB_OPEN -> SUBMIT VIA JOB -> JOB_CLOSE con avvio immediato
    lv_ok = abap_false.
    CLEAR lv_msg.

    CALL FUNCTION 'JOB_OPEN'
      EXPORTING
        jobname  = lv_job
      IMPORTING
        jobcount = lv_jobcnt
      EXCEPTIONS
        OTHERS   = 1.
    IF sy-subrc <> 0.
      lv_msg = 'JOB_OPEN fallita'.
    ELSE.
      TRY.
          SUBMIT (xv_program)
            WITH SELECTION-TABLE lt_job_params
            VIA JOB lv_job NUMBER lv_jobcnt
            AND RETURN.
          IF sy-subrc <> 0.
            lv_msg = 'SUBMIT VIA JOB fallita'.
          ELSE.
            CALL FUNCTION 'JOB_CLOSE'
              EXPORTING
                jobname   = lv_job
                jobcount  = lv_jobcnt
                strtimmed = abap_true
              EXCEPTIONS
                OTHERS    = 1.
            IF sy-subrc <> 0.
              lv_msg = 'JOB_CLOSE fallita'.
            ELSE.
              lv_ok = abap_true.
            ENDIF.
          ENDIF.
        CATCH cx_sy_program_not_found INTO DATA(lx_prog).
          lv_msg = lx_prog->get_text( ).
      ENDTRY.
    ENDIF.

    IF lv_ok = abap_true.
      INSERT VALUE #( jobname = lv_job jobcount = lv_jobcnt key = lv_key status = 'L' )
        INTO TABLE gt_job_reg.
      gv_active_jobs = gv_active_jobs + 1.
    ELSE.
      INSERT VALUE #( jobname = lv_job key = lv_key status = 'E' msg = lv_msg )
        INTO TABLE gt_job_reg.
      DELETE FROM DATABASE indx(zi) ID lv_key.
    ENDIF.

    PERFORM zbp_show_job_progress USING lv_chunks lv_cnt.

    lv_from = lv_to + 1.
  ENDWHILE.

  " Attesa finale: esce solo quando tutti i job sono terminati
  PERFORM zbp_poll_jobs.
  WHILE gv_active_jobs > 0.
    PERFORM zbp_show_job_progress USING lv_chunks lv_cnt.
    WAIT UP TO 5 SECONDS.
    PERFORM zbp_poll_jobs.
  ENDWHILE.
  PERFORM zbp_show_job_progress USING lv_chunks lv_cnt.
  CALL FUNCTION 'DB_COMMIT'.

  IF lines( yt_result ) <> lv_total.
    DATA lv_err_txt TYPE string.
    LOOP AT gt_job_reg ASSIGNING FIELD-SYMBOL(<ls_err>) WHERE status <> 'O'.
      lv_err_txt = |{ <ls_err>-jobname }: { <ls_err>-msg }|.
      EXIT.
    ENDLOOP.
    MESSAGE |Elaborati { lines( yt_result ) } su { lv_total }: { lv_err_txt }|
      TYPE 'S'
      DISPLAY LIKE 'W'.
  ENDIF.


ENDFORM.

*&---------------------------------------------------------------------*
*& Controlla lo stato dei job lanciati in TBTCO: per i terminati legge
*& il risultato dal cluster ZO, lo accoda al result e pulisce i cluster.
*&---------------------------------------------------------------------*
FORM zbp_poll_jobs.

  DATA: lv_status TYPE tbtco-status,
        lr_part   TYPE REF TO data,
        ls_indx   TYPE indx.

  FIELD-SYMBOLS: <lt_res>  TYPE STANDARD TABLE,
                 <lt_part> TYPE STANDARD TABLE.

  ASSIGN gr_job_result->* TO <lt_res>.

  LOOP AT gt_job_reg ASSIGNING FIELD-SYMBOL(<ls_reg>) WHERE status = 'L'.

    SELECT SINGLE status FROM tbtco
      INTO lv_status
      WHERE jobname  = <ls_reg>-jobname
        AND jobcount = <ls_reg>-jobcount.

    IF sy-subrc <> 0.
      <ls_reg>-status = 'E'.
      <ls_reg>-msg    = 'Job non trovato in TBTCO'.
      CONTINUE.
    ENDIF.

    CASE lv_status.

      WHEN 'F'.
        CREATE DATA lr_part LIKE <lt_res>.
        ASSIGN lr_part->* TO <lt_part>.

        TRY.
            IMPORT result = <lt_part>
              FROM DATABASE indx(zo) TO ls_indx ID <ls_reg>-key.
            IF sy-subrc = 0.
              APPEND LINES OF <lt_part> TO <lt_res>.
              <ls_reg>-status = 'O'.
            ELSE.
              <ls_reg>-status = 'E'.
              <ls_reg>-msg    = 'Risultato assente nel cluster'.
            ENDIF.
          CATCH cx_sy_import_mismatch_error INTO DATA(lx_imp).
            <ls_reg>-status = 'E'.
            <ls_reg>-msg    = lx_imp->get_text( ).
        ENDTRY.

        DELETE FROM DATABASE indx(zi) ID <ls_reg>-key.
        DELETE FROM DATABASE indx(zo) ID <ls_reg>-key.

      WHEN 'A'.
        <ls_reg>-status = 'E'.
        <ls_reg>-msg    = 'Job annullato: vedere SM37'.
        DELETE FROM DATABASE indx(zi) ID <ls_reg>-key.
        DELETE FROM DATABASE indx(zo) ID <ls_reg>-key.

    ENDCASE.
  ENDLOOP.

  CALL FUNCTION 'DB_COMMIT'.

  gv_active_jobs = 0.
  LOOP AT gt_job_reg TRANSPORTING NO FIELDS WHERE status = 'L'.
    gv_active_jobs = gv_active_jobs + 1.
  ENDLOOP.
ENDFORM.

*&---------------------------------------------------------------------*
*& Avanzamento nella status bar: job lanciati, terminati, in corso.
*&---------------------------------------------------------------------*
FORM zbp_show_job_progress USING xv_total    TYPE i
                                 xv_launched TYPE i.

  DATA: lv_done TYPE i,
        lv_pct  TYPE i,
        lv_text TYPE c LENGTH 70.

  IF xv_total = 0.
    RETURN.
  ENDIF.

  LOOP AT gt_job_reg TRANSPORTING NO FIELDS WHERE status <> 'L'.
    lv_done = lv_done + 1.
  ENDLOOP.

  lv_pct  = lv_done * 100 DIV xv_total.
  lv_text = |Job { xv_launched }/{ xv_total } lanciati, { lv_done } terminati, { gv_active_jobs } in corso|.

  CALL FUNCTION 'SAPGUI_PROGRESS_INDICATOR'
    EXPORTING
      percentage = lv_pct
      text       = lv_text.
ENDFORM.